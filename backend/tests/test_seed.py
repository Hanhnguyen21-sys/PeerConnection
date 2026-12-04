"""database/seed.sql (demo data) and database/unseed.sql.

The files are meant for the Supabase SQL Editor. These tests run them against
the local test database so they keep working as the schema changes, and so
the demo data never breaks a rule the API enforces.
"""
from datetime import datetime, timedelta
from uuid import UUID

import psycopg
import pytest

from app import campus_time
from pg import DATABASE_DIR, SETUP_FILES, TESTS_DIR, connect, create_database, run_sql_file

SEED = DATABASE_DIR / "seed.sql"
UNSEED = DATABASE_DIR / "unseed.sql"
TABLES = ["users", "locations", "events", "shifts", "registrations", "attendance"]
SUPERVISOR = UUID("5eed0000-0000-4000-8000-000000000001")  # Monica Alvarez
EDUCATOR = UUID("5eed0000-0000-4000-8000-000000000004")  # Maya Chen

# Each query returns the rows that break a rule the API enforces.
RULES = {
    "organizers are supervisors": """
        SELECT event_id FROM public.events JOIN public.users ON user_id = organizer_id
        WHERE role <> 'supervisor'
    """,
    "every event has a shift": """
        SELECT event_id FROM public.events
        WHERE NOT EXISTS (SELECT 1 FROM public.shifts WHERE shifts.event_id = events.event_id)
    """,
    "only peer educators register": """
        SELECT registration_id FROM public.registrations JOIN public.users USING (user_id)
        WHERE role <> 'peer_educator'
    """,
    "nobody is registered for a draft": """
        SELECT registration_id FROM public.registrations
        JOIN public.shifts USING (shift_id) JOIN public.events USING (event_id)
        WHERE events.status = 'draft'
    """,
    "one active registration per person per event": """
        SELECT user_id, event_id FROM public.registrations JOIN public.shifts USING (shift_id)
        WHERE status = 'active' GROUP BY user_id, event_id HAVING count(*) > 1
    """,
    "never over capacity": """
        SELECT shift_id FROM public.shifts JOIN public.registrations USING (shift_id)
        WHERE registrations.status = 'active'
        GROUP BY shift_id, capacity HAVING count(*) > capacity
    """,
    "no overlapping shifts for one person": """
        SELECT a.registration_id
        FROM public.registrations AS a
        JOIN public.shifts AS a_shift ON a_shift.shift_id = a.shift_id
        JOIN public.registrations AS b ON b.user_id = a.user_id AND b.registration_id <> a.registration_id
        JOIN public.shifts AS b_shift ON b_shift.shift_id = b.shift_id
        WHERE a.status = 'active' AND b.status = 'active'
          AND a_shift.shift_date = b_shift.shift_date
          AND a_shift.start_time < b_shift.end_time AND a_shift.end_time > b_shift.start_time
    """,
    "attendance only for active registrations on started shifts of published events": """
        SELECT attendance_id FROM public.attendance
        JOIN public.registrations USING (registration_id)
        JOIN public.shifts USING (shift_id) JOIN public.events USING (event_id)
        WHERE registrations.status <> 'active' OR events.status <> 'published'
           OR (shift_date + start_time) AT TIME ZONE 'America/Los_Angeles' > now()
    """,
    "credited minutes fit the shift, and are 0 when absent": """
        SELECT attendance_id FROM public.attendance
        JOIN public.registrations USING (registration_id) JOIN public.shifts USING (shift_id)
        WHERE credited_minutes > EXTRACT(EPOCH FROM end_time - start_time) / 60
           OR (participation_status = 'absent' AND credited_minutes <> 0)
    """,
    "nothing happens in the future": """
        SELECT 'event' FROM public.events
        WHERE created_at > now() OR updated_at > now() OR cancelled_at > now()
        UNION ALL SELECT 'registration' FROM public.registrations WHERE created_at > now()
        UNION ALL SELECT 'account' FROM auth.users WHERE created_at > now()
    """,
    "accounts come before the events and sign-ups they make": """
        SELECT event_id::text FROM public.events JOIN auth.users ON id = organizer_id
        WHERE events.created_at <= auth.users.created_at
        UNION ALL
        SELECT registration_id::text FROM public.registrations JOIN auth.users ON id = user_id
        WHERE registrations.created_at <= auth.users.created_at
    """,
    "sign-ups happen after the event is posted and before the shift starts": """
        SELECT registration_id FROM public.registrations
        JOIN public.shifts USING (shift_id) JOIN public.events USING (event_id)
        WHERE registrations.created_at <= events.created_at
           OR registrations.created_at >= (shift_date + start_time) AT TIME ZONE 'America/Los_Angeles'
    """,
    "only cancelled events have cancelled_at": """
        SELECT event_id FROM public.events WHERE (status = 'cancelled') <> (cancelled_at IS NOT NULL)
    """,
    "names and emails match the Auth accounts": """
        SELECT user_id FROM public.users JOIN auth.users ON id = user_id
        WHERE public.users.email <> auth.users.email OR name <> raw_user_meta_data ->> 'name'
    """,
}


@pytest.fixture(autouse=True)
def real_time(clock):
    """seed.sql dates everything from the database's now(), so the app must use
    the real campus time here too, not the tests' usual frozen 2030 clock."""
    clock.set(datetime.now(campus_time.CAMPUS_TIME_ZONE).replace(tzinfo=None, second=0, microsecond=0))


def counts(conn):
    result = {table: conn.execute(f"SELECT count(*)::int AS n FROM public.{table}").fetchone()["n"] for table in TABLES}
    result["auth.users"] = conn.execute("SELECT count(*)::int AS n FROM auth.users").fetchone()["n"]
    return result


def grouped(conn, query):
    return {row["key"]: row["n"] for row in conn.execute(query).fetchall()}


@pytest.fixture
def seeded(db):
    run_sql_file(db, SEED)
    return db


def test_adds_20_rows_to_every_table(seeded):
    assert counts(seeded) == {table: 20 for table in TABLES + ["auth.users"]}


def test_has_a_realistic_mix(seeded):
    assert grouped(seeded, "SELECT role AS key, count(*)::int AS n FROM public.users GROUP BY 1") == {
        "supervisor": 3, "peer_educator": 17,
    }
    assert grouped(seeded, "SELECT status AS key, count(*)::int AS n FROM public.events GROUP BY 1") == {
        "published": 16, "draft": 2, "cancelled": 2,
    }
    today = campus_time.campus_now().date()
    published = seeded.execute(
        """
        SELECT shift_date FROM public.shifts JOIN public.events USING (event_id)
        WHERE events.status = 'published'
        """
    ).fetchall()
    assert sum(row["shift_date"] < today for row in published) == 8
    assert sum(row["shift_date"] > today for row in published) == 8
    assert grouped(
        seeded, "SELECT participation_status AS key, count(*)::int AS n FROM public.attendance GROUP BY 1"
    ) == {"attended": 17, "absent": 3}
    # Every peer educator has signed up at least once.
    assert seeded.execute(
        "SELECT count(DISTINCT user_id)::int AS n FROM public.registrations"
    ).fetchone()["n"] == 17


@pytest.mark.parametrize("rule", RULES)
def test_follows_the_rules(seeded, rule):
    assert seeded.execute(RULES[rule]).fetchall() == []


def test_the_rule_checks_catch_bad_data(seeded):
    """The queries above aren't vacuous: breaking the data trips them."""
    seeded.execute(
        """
        UPDATE public.attendance SET credited_minutes = 10000
        WHERE attendance_id = (SELECT min(attendance_id) FROM public.attendance)
        """
    )
    seeded.execute(
        "UPDATE public.shifts SET capacity = 1 WHERE shift_id IN (SELECT shift_id FROM public.registrations)"
    )
    assert seeded.execute(RULES["credited minutes fit the shift, and are 0 when absent"]).fetchall()
    assert seeded.execute(RULES["never over capacity"]).fetchall()


def test_second_run_stops_and_changes_nothing(seeded):
    before = counts(seeded)
    with pytest.raises(psycopg.errors.RaiseException, match="already loaded"):
        run_sql_file(seeded, SEED)
    seeded.execute("ROLLBACK")  # the file's BEGIN left this session's transaction open
    assert counts(seeded) == before


def test_reuses_a_location_the_team_already_added(db, make):
    location = make.location(building="student union", room_or_area=" Ballroom  A ")
    run_sql_file(db, SEED)
    assert counts(db)["locations"] == 20  # 19 new plus the team's
    assert make.one(
        "SELECT count(*)::int AS n FROM public.shifts WHERE location_id = %s", (location,)
    )["n"] == 3


def test_unseed_removes_only_the_demo_data(db, make):
    # The team's own data, before and after seeding.
    teammate = make.supervisor(name="Team Supervisor")
    peer = make.user(name="Team Peer")
    team_location = make.location(building="Student Union", room_or_area="Ballroom A")
    team_shift = make.shift(make.event(organizer=teammate), location=team_location)
    make.registration(peer, team_shift)
    before = counts(db)

    run_sql_file(db, SEED)
    # A teammate signs up for demo shifts, and gets attendance on a finished one.
    upcoming, finished = (
        make.one(
            "SELECT shift_id FROM public.shifts JOIN public.events USING (event_id) WHERE title = %s",
            (title,),
        )["shift_id"]
        for title in ("Flu Shot Clinic Check-in Volunteers", "Calculus Peer Tutoring Session")
    )
    make.registration(peer, upcoming)
    make.one(
        """
        INSERT INTO public.attendance (registration_id, participation_status, credited_minutes)
        VALUES (%s, 'attended', 120) RETURNING attendance_id
        """,
        (make.registration(peer, finished),),
    )

    run_sql_file(db, UNSEED)
    assert counts(db) == before
    assert make.one("SELECT count(*)::int AS n FROM public.registrations WHERE shift_id = %s", (team_shift,))["n"] == 1
    assert make.one("SELECT location_id FROM public.shifts WHERE shift_id = %s", (team_shift,))["location_id"] == team_location

    run_sql_file(db, UNSEED)  # safe to run again
    assert counts(db) == before
    run_sql_file(db, SEED)  # and the demo data can be loaded again
    assert counts(db)["events"] == before["events"] + 20


@pytest.mark.parametrize(
    "files, message",
    [
        (SETUP_FILES[:-1], "make_registrations_bcnf.sql"),
        (
            [str(TESTS_DIR / "sql" / "schema_v2_before_registration_rules.sql"), "create_user_trigger.sql",
             "add_location_details.sql", "add_event_status_and_registrations.sql"],
            "attendance table is missing",
        ),
    ],
    ids=["registrations-not-bcnf", "no-attendance-table"],
)
def test_stops_on_a_database_that_isnt_up_to_date(database, files, message):
    create_database(database, "seed_outdated", files)
    with connect(database, "seed_outdated") as conn:
        with pytest.raises(psycopg.errors.RaiseException, match=message):
            run_sql_file(conn, SEED)
        conn.execute("ROLLBACK")
        assert conn.execute("SELECT count(*)::int AS n FROM auth.users").fetchone()["n"] == 0
        assert conn.execute("SELECT count(*)::int AS n FROM public.locations").fetchone()["n"] == 0


def test_the_app_shows_the_demo_data(seeded, api):
    today = campus_time.campus_now().date()

    events = api.get("/api/events", SUPERVISOR)
    assert events.status_code == 200
    assert len(events.json()) == 20

    orientation = seeded.execute(
        """
        SELECT shift_id FROM public.shifts JOIN public.events USING (event_id)
        WHERE title = 'New Student Orientation Peer Mentors'
        """
    ).fetchone()["shift_id"]
    roster = api.get(f"/api/shifts/{orientation}/attendance", SUPERVISOR)
    assert roster.status_code == 200
    assert roster.json()["summary"] == {
        "registered": 4, "attended": 4, "absent": 0, "unmarked": 0, "credited_minutes": 690,
    }

    window = {"from": str(today - timedelta(days=90)), "to": str(today + timedelta(days=60))}
    summary = api.get("/api/attendance/summary", SUPERVISOR, params=window)
    assert summary.status_code == 200
    assert summary.json()["totals"] == {
        "peer_educators": 17, "shifts_attended": 17, "shifts_absent": 3, "credited_minutes": 2310,
    }
    assert api.get("/api/reports/staffing", SUPERVISOR, params=window).status_code == 200

    listed = api.get("/api/educator/events", EDUCATOR)
    assert listed.status_code == 200
    assert "Flu Shot Clinic Check-in Volunteers" in listed.text
    assert "Spring Orientation Peer Mentors" not in listed.text  # drafts stay hidden

    mine = api.get("/api/me/attendance", EDUCATOR)
    assert mine.json()["summary"] == {"shifts_attended": 2, "shifts_absent": 0, "credited_minutes": 270}

    flu = seeded.execute(
        """
        SELECT shift_id FROM public.shifts JOIN public.events USING (event_id)
        WHERE title = 'Flu Shot Clinic Check-in Volunteers'
        """
    ).fetchone()["shift_id"]
    assert api.register(EDUCATOR, flu).status_code == 201
