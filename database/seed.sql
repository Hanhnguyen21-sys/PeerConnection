-- Demo data: 20 rows in each table (users, locations, events, shifts,
-- registrations, attendance). Run once in the Supabase SQL Editor after the
-- files in README step 2. To remove it again, run unseed.sql.
--
-- - 3 supervisors and 17 peer educators. They exist only as data: none of
--   them has a password, so nobody can sign in as them. Emails use the
--   example.edu domain so no real inbox ever gets mail.
-- - 20 events, one shift each, at real SJSU buildings. Dates are relative to
--   the day you run this file (campus time), so there are always 8 finished
--   events, 8 upcoming ones, 2 drafts and 2 cancelled ones.
-- - The 20 registrations are all on the 8 finished events, and each has an
--   attendance record (17 attended, 3 absent). The upcoming shifts are open,
--   so signing up can be shown live.
-- - The data follows the same rules as the API: only supervisors organize,
--   one shift per person per event, no overlapping shifts, never over
--   capacity, attendance only on started shifts of published events, and
--   credited minutes never more than the shift's length.
--
-- It only adds rows. Everything runs in one transaction: if any step fails,
-- nothing is changed. Running it a second time stops with a message.

BEGIN;

-- 1. Checks ------------------------------------------------------------------

DO $$
BEGIN
    IF to_regclass('public.attendance') IS NULL THEN
        RAISE EXCEPTION 'The attendance table is missing. Run add_registration_rules_and_attendance.sql (README step 2) first.';
    END IF;
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'registrations' AND column_name = 'event_id'
    ) THEN
        RAISE EXCEPTION 'registrations still has event_id. Run make_registrations_bcnf.sql (README step 2) first.';
    END IF;
    IF EXISTS (SELECT 1 FROM auth.users WHERE id = '5eed0000-0000-4000-8000-000000000001')
       OR EXISTS (SELECT 1 FROM public.users WHERE user_id = '5eed0000-0000-4000-8000-000000000001') THEN
        RAISE EXCEPTION 'The demo data is already loaded. To load it again, run unseed.sql first.';
    END IF;
END;
$$;

-- "Today" on campus, so the dates make sense whenever this file is run.
CREATE TEMP TABLE seed_clock ON COMMIT DROP AS
SELECT (now() AT TIME ZONE 'America/Los_Angeles')::date AS today;

-- 2. Users -------------------------------------------------------------------

CREATE TEMP TABLE seed_people (
    person INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    role TEXT NOT NULL
) ON COMMIT DROP;

INSERT INTO seed_people (person, name, role) VALUES
    (1, 'Monica Alvarez', 'supervisor'),
    (2, 'Daniel Okafor', 'supervisor'),
    (3, 'Grace Liu', 'supervisor'),
    (4, 'Maya Chen', 'peer_educator'),
    (5, 'Jordan Lee', 'peer_educator'),
    (6, 'Priya Patel', 'peer_educator'),
    (7, 'Diego Ramirez', 'peer_educator'),
    (8, 'Aisha Khan', 'peer_educator'),
    (9, 'Ethan Nguyen', 'peer_educator'),
    (10, 'Sofia Garcia', 'peer_educator'),
    (11, 'Liam Johnson', 'peer_educator'),
    (12, 'Hana Kim', 'peer_educator'),
    (13, 'Noah Williams', 'peer_educator'),
    (14, 'Riley Brooks', 'peer_educator'),
    (15, 'Arjun Mehta', 'peer_educator'),
    (16, 'Camila Torres', 'peer_educator'),
    (17, 'Marcus Thompson', 'peer_educator'),
    (18, 'Leilani Kahale', 'peer_educator'),
    (19, 'Omar Haddad', 'peer_educator'),
    (20, 'Emily Tran', 'peer_educator');

-- Fixed ids (5eed0000-...-0000000000NN) so unseed.sql can find these rows.
ALTER TABLE seed_people
    ADD COLUMN user_id UUID,
    ADD COLUMN email TEXT;
UPDATE seed_people SET
    user_id = ('5eed0000-0000-4000-8000-' || lpad(person::text, 12, '0'))::uuid,
    email = lower(replace(name, ' ', '.')) || '@example.edu';

-- Supabase Auth accounts. The token columns are '' rather than NULL because
-- Supabase Auth can't read NULLs there (the Authentication page would fail to
-- list users). The empty password means nobody can sign in with them.
INSERT INTO auth.users (
    instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change_token_new, email_change
)
SELECT
    '00000000-0000-0000-0000-000000000000', people.user_id, 'authenticated', 'authenticated',
    people.email, '', joined.at,
    '{"provider": "email", "providers": ["email"]}'::jsonb,
    jsonb_build_object('name', people.name),
    joined.at, joined.at,
    '', '', '', ''
FROM seed_people AS people
CROSS JOIN seed_clock AS clock
-- Accounts were made over the weeks before the first event.
CROSS JOIN LATERAL (
    SELECT ((clock.today - 70 + people.person) + time '10:00')
               AT TIME ZONE 'America/Los_Angeles' AS at
) AS joined;

-- create_user_trigger.sql has already added these as peer educators; this
-- sets the names and roles (and adds the rows if the trigger isn't there).
INSERT INTO public.users (user_id, name, email, role)
SELECT user_id, name, email, role FROM seed_people
ON CONFLICT (user_id) DO UPDATE
    SET name = EXCLUDED.name, email = EXCLUDED.email, role = EXCLUDED.role;

-- 3. Locations ---------------------------------------------------------------

CREATE TEMP TABLE seed_locations (
    building TEXT NOT NULL,
    room_or_area TEXT NOT NULL,
    directions TEXT,
    map_url TEXT
) ON COMMIT DROP;

INSERT INTO seed_locations (building, room_or_area, directions, map_url) VALUES
    ('Martin Luther King Jr. Library', 'Room 255',
     'Take the elevators to the 2nd floor and turn left past the study rooms.',
     'https://www.google.com/maps/search/?api=1&query=King+Library+San+Jose'),
    ('Martin Luther King Jr. Library', '1st Floor Lobby',
     'Just inside the main entrance, next to the information desk.',
     'https://www.google.com/maps/search/?api=1&query=King+Library+San+Jose'),
    ('Student Union', 'Ballroom A',
     'Main entrance on the east side, then follow signs to the ballrooms.',
     'https://www.google.com/maps/search/?api=1&query=Student+Union+San+Jose+State'),
    ('Student Union', 'Ballroom B',
     'Main entrance on the east side; Ballroom B is next to Ballroom A.',
     'https://www.google.com/maps/search/?api=1&query=Student+Union+San+Jose+State'),
    ('Clark Hall', 'Room 118', NULL,
     'https://www.google.com/maps/search/?api=1&query=Clark+Hall+San+Jose+State'),
    ('Engineering Building', 'Room 189',
     'Enter from the courtyard; the room is next to the student lounge.',
     'https://www.google.com/maps/search/?api=1&query=Engineering+Building+San+Jose+State'),
    ('Student Wellness Center', 'Multipurpose Room',
     'Check in at the front desk and they will point you to the room.',
     'https://www.google.com/maps/search/?api=1&query=Student+Wellness+Center+San+Jose'),
    ('Sweeney Hall', 'Room 120', NULL,
     'https://www.google.com/maps/search/?api=1&query=Sweeney+Hall+San+Jose+State'),
    ('Boccardo Business Complex', 'Room 102',
     'Use the entrance facing the Seventh Street Plaza.',
     'https://www.google.com/maps/search/?api=1&query=Boccardo+Business+Complex+San+Jose+State'),
    ('Duncan Hall', 'Room 135', NULL,
     'https://www.google.com/maps/search/?api=1&query=Duncan+Hall+San+Jose+State'),
    ('Washington Square Hall', 'Room 109', NULL, NULL),
    ('Hugh Gillis Hall', 'Room 122',
     'First floor, at the end of the main hallway.',
     'https://www.google.com/maps/search/?api=1&query=Hugh+Gillis+Hall+San+Jose+State'),
    ('MacQuarrie Hall', 'Room 222', NULL,
     'https://www.google.com/maps/search/?api=1&query=MacQuarrie+Hall+San+Jose+State'),
    ('Dwight Bentel Hall', 'Room 133', NULL, NULL),
    ('Spartan Recreation and Aquatic Center', 'Main Lobby',
     'Inside the main doors, before the turnstiles. No membership needed.',
     'https://www.google.com/maps/search/?api=1&query=Spartan+Recreation+and+Aquatic+Center'),
    ('Tower Hall', 'Tower Lawn',
     'Outdoors on the lawn in front of Tower Hall. Look for the Peer Connections table.',
     'https://www.google.com/maps/search/?api=1&query=Tower+Hall+San+Jose+State'),
    ('Science Building', 'Room 142', NULL,
     'https://www.google.com/maps/search/?api=1&query=Science+Building+San+Jose+State'),
    ('Dudley Moorhead Hall', 'Room 166', NULL, NULL),
    ('Morris Dailey Auditorium', 'Main Hall',
     'Enter from the front steps facing Tower Lawn.',
     'https://www.google.com/maps/search/?api=1&query=Morris+Dailey+Auditorium'),
    ('Associated Students House', 'Main Room', NULL,
     'https://www.google.com/maps/search/?api=1&query=Associated+Students+House+San+Jose+State');

-- Same duplicate rule as the API: case and extra spaces don't count, and a
-- location the team already added is reused instead of copied.
INSERT INTO public.locations (building, room_or_area, directions, map_url)
SELECT seed.building, seed.room_or_area, seed.directions, seed.map_url
FROM seed_locations AS seed
WHERE NOT EXISTS (
    SELECT 1 FROM public.locations AS existing
    WHERE lower(regexp_replace(btrim(existing.building), '\s+', ' ', 'g')) = lower(seed.building)
      AND lower(regexp_replace(btrim(existing.room_or_area), '\s+', ' ', 'g')) = lower(seed.room_or_area)
);

-- 4. Events and their shifts -------------------------------------------------

-- One shift per event. day is days from today (negative = already happened);
-- the event was created lead_days before its shift, and a cancelled event was
-- cancelled cancelled_days before it.
CREATE TEMP TABLE seed_events (
    event_key INTEGER PRIMARY KEY,
    title TEXT NOT NULL,
    description TEXT NOT NULL,
    is_urgent BOOLEAN NOT NULL,
    status TEXT NOT NULL,
    organizer INTEGER NOT NULL,
    day INTEGER NOT NULL,
    start_time TIME NOT NULL,
    end_time TIME NOT NULL,
    building TEXT NOT NULL,
    room_or_area TEXT NOT NULL,
    capacity INTEGER NOT NULL,
    lead_days INTEGER NOT NULL,
    cancelled_days INTEGER
) ON COMMIT DROP;

INSERT INTO seed_events VALUES
    -- Finished
    (1, 'New Student Orientation Peer Mentors',
     'Peer mentors walk new students through campus resources and answer questions about their first week.',
     false, 'published', 1, -45, '09:00', '12:00', 'Student Union', 'Ballroom A', 4, 21, NULL),
    (2, 'Welcome Week Resource Fair',
     'Staff the Peer Connections table, hand out resource guides and help students find campus services.',
     false, 'published', 2, -38, '10:00', '14:00', 'Tower Hall', 'Tower Lawn', 5, 20, NULL),
    (3, 'Library Research Skills Drop-in',
     'Help students find articles in the library databases and set up citations for their first papers.',
     false, 'published', 3, -31, '13:00', '15:00', 'Martin Luther King Jr. Library', 'Room 255', 3, 18, NULL),
    (4, 'Study Skills Workshop: Time Management',
     'Co-facilitate a workshop on weekly planning and beating procrastination, then answer questions.',
     false, 'published', 1, -24, '15:00', '16:30', 'Clark Hall', 'Room 118', 3, 16, NULL),
    (5, 'Midterm Study Jam',
     'Evening group study session with a peer educator at every table. Snacks provided.',
     false, 'published', 2, -17, '17:00', '19:00', 'Student Union', 'Ballroom B', 4, 14, NULL),
    (6, 'Stress Less Week: Mindfulness Table',
     'Run the mindfulness table: guided breathing, stress-relief kits and info on counseling services.',
     false, 'published', 3, -10, '11:00', '13:00', 'Student Wellness Center', 'Multipurpose Room', 3, 12, NULL),
    (7, 'Financial Literacy Workshop Helpers',
     'Help students build a semester budget and learn about financial aid deadlines.',
     false, 'published', 1, -6, '12:00', '13:30', 'Boccardo Business Complex', 'Room 102', 2, 10, NULL),
    (8, 'Calculus Peer Tutoring Session',
     'Drop-in tutoring for Calculus I and II before the second midterm.',
     false, 'published', 2, -3, '18:00', '20:00', 'Engineering Building', 'Room 189', 3, 9, NULL),
    -- Cancelled (before anyone signed up)
    (9, 'Outdoor Movie Night Info Booth',
     'Cancelled because of rain in the forecast.',
     false, 'cancelled', 3, -14, '19:00', '21:00', 'Tower Hall', 'Tower Lawn', 2, 12, 2),
    (10, 'Career Fair Volunteer Desk',
     'Cancelled: the career center moved fair check-in online.',
     false, 'cancelled', 2, 5, '11:00', '14:00', 'Student Union', 'Ballroom A', 3, 10, 7),
    -- Upcoming
    (11, 'Flu Shot Clinic Check-in Volunteers',
     'Greet students, check them in and help with forms at the campus flu shot clinic.',
     true, 'published', 3, 2, '10:00', '13:00', 'Student Wellness Center', 'Multipurpose Room', 4, 8, NULL),
    (12, 'Writing Center Drop-in Hours',
     'Help students outline and revise essays. Bring a laptop.',
     false, 'published', 3, 3, '09:00', '11:00', 'Clark Hall', 'Room 118', 2, 9, NULL),
    (13, 'Basic Needs Resource Table',
     'Share information about the food pantry, CalFresh and emergency grants.',
     false, 'published', 2, 4, '14:00', '16:00', 'Student Union', 'Ballroom B', 3, 10, NULL),
    (14, 'Finals Week Math Support',
     'Extra coverage for calculus and statistics review before finals.',
     true, 'published', 1, 8, '18:00', '20:00', 'Engineering Building', 'Room 189', 5, 12, NULL),
    (15, 'Course Registration Help Desk',
     'Help students plan their schedules and fix registration holds for next semester.',
     false, 'published', 3, 9, '12:00', '14:00', 'Martin Luther King Jr. Library', '1st Floor Lobby', 3, 12, NULL),
    (16, 'Finals Exam Cram Night',
     'Late-night study hall during finals. Peer educators answer questions and keep the room running.',
     true, 'published', 2, 12, '19:00', '22:00', 'Martin Luther King Jr. Library', 'Room 255', 6, 14, NULL),
    (17, 'Study Abroad Info Session Support',
     'Share your study abroad experience and help with sign-in at the info session.',
     false, 'published', 1, 15, '16:00', '17:30', 'Hugh Gillis Hall', 'Room 122', 2, 16, NULL),
    (18, 'Mental Health First Aid Training',
     'Required training for new peer educators, led by Counseling and Psychological Services.',
     false, 'published', 3, 20, '09:00', '12:00', 'Sweeney Hall', 'Room 120', 12, 21, NULL),
    -- Drafts (hidden from peer educators until published)
    (19, 'Peer Educator Training: Inclusive Facilitation',
     'Draft: workshop on leading discussions that include everyone.',
     false, 'draft', 1, 28, '09:00', '12:00', 'Sweeney Hall', 'Room 120', 15, 31, NULL),
    (20, 'Spring Orientation Peer Mentors',
     'Draft: peer mentors for spring new student orientation.',
     false, 'draft', 1, 40, '09:00', '12:00', 'Student Union', 'Ballroom A', 6, 41, NULL);

INSERT INTO public.events (title, description, is_urgent, status, organizer_id, created_at, updated_at, cancelled_at)
SELECT
    seed.title, seed.description, seed.is_urgent, seed.status, people.user_id,
    stamps.created_at,
    COALESCE(stamps.cancelled_at, stamps.created_at),
    stamps.cancelled_at
FROM seed_events AS seed
JOIN seed_people AS people ON people.person = seed.organizer
CROSS JOIN seed_clock AS clock
CROSS JOIN LATERAL (
    SELECT
        ((clock.today + seed.day - seed.lead_days) + time '09:30')
            AT TIME ZONE 'America/Los_Angeles' AS created_at,
        ((clock.today + seed.day - seed.cancelled_days) + time '16:00')
            AT TIME ZONE 'America/Los_Angeles' AS cancelled_at
) AS stamps
ORDER BY seed.event_key;

-- Seed events are found again by organizer and title (both unique here).
CREATE TEMP TABLE seed_event_ids ON COMMIT DROP AS
SELECT seed.event_key, events.event_id
FROM seed_events AS seed
JOIN seed_people AS people ON people.person = seed.organizer
JOIN public.events ON events.organizer_id = people.user_id AND events.title = seed.title;

INSERT INTO public.shifts (event_id, location_id, shift_date, start_time, end_time, capacity)
SELECT
    ids.event_id,
    (
        SELECT min(locations.location_id) FROM public.locations
        WHERE lower(regexp_replace(btrim(locations.building), '\s+', ' ', 'g')) = lower(seed.building)
          AND lower(regexp_replace(btrim(locations.room_or_area), '\s+', ' ', 'g')) = lower(seed.room_or_area)
    ),
    clock.today + seed.day, seed.start_time, seed.end_time, seed.capacity
FROM seed_events AS seed
JOIN seed_event_ids AS ids USING (event_key)
CROSS JOIN seed_clock AS clock
ORDER BY seed.event_key;

-- 5. Registrations -----------------------------------------------------------

-- Who signed up for which finished event, and how many days before the shift.
CREATE TEMP TABLE seed_registrations (
    event_key INTEGER NOT NULL,
    person INTEGER NOT NULL,
    days_before INTEGER NOT NULL,
    PRIMARY KEY (event_key, person)
) ON COMMIT DROP;

INSERT INTO seed_registrations (event_key, person, days_before) VALUES
    (1, 4, 18), (1, 5, 15), (1, 6, 12), (1, 7, 9),
    (2, 8, 17), (2, 9, 11), (2, 10, 6),
    (3, 11, 14), (3, 12, 8),
    (4, 13, 12), (4, 14, 10), (4, 4, 5),
    (5, 15, 11), (5, 16, 9), (5, 5, 6), (5, 17, 2),
    (6, 18, 10), (6, 19, 4),
    (7, 20, 7),
    (8, 6, 5);

INSERT INTO public.registrations (shift_id, user_id, status, created_at)
SELECT
    shifts.shift_id, people.user_id, 'active',
    -- Spread sign-up times over the day.
    ((shifts.shift_date - seed.days_before) + time '08:15' + seed.person * interval '37 minutes')
        AT TIME ZONE 'America/Los_Angeles'
FROM seed_registrations AS seed
JOIN seed_event_ids AS ids USING (event_key)
JOIN public.shifts ON shifts.event_id = ids.event_id
JOIN seed_people AS people ON people.person = seed.person
ORDER BY shifts.shift_date, seed.days_before DESC, seed.person;

-- 6. Attendance --------------------------------------------------------------

-- Everyone not listed here attended the whole shift. credited_minutes NULL
-- means the full length of the shift.
CREATE TEMP TABLE seed_attendance_exceptions (
    event_key INTEGER NOT NULL,
    person INTEGER NOT NULL,
    participation_status TEXT NOT NULL,
    credited_minutes INTEGER,
    PRIMARY KEY (event_key, person)
) ON COMMIT DROP;

INSERT INTO seed_attendance_exceptions VALUES
    (1, 7, 'attended', 150),  -- left 30 minutes early
    (2, 9, 'absent', 0),
    (2, 10, 'attended', 180), -- arrived an hour late
    (4, 14, 'absent', 0),
    (5, 16, 'absent', 0),
    (6, 19, 'attended', 90);  -- covered the first 90 minutes

INSERT INTO public.attendance (registration_id, participation_status, credited_minutes)
SELECT
    registrations.registration_id,
    COALESCE(exception.participation_status, 'attended'),
    COALESCE(
        exception.credited_minutes,
        (EXTRACT(EPOCH FROM shifts.end_time - shifts.start_time) / 60)::int
    )
FROM seed_registrations AS seed
JOIN seed_event_ids AS ids USING (event_key)
JOIN public.shifts ON shifts.event_id = ids.event_id
JOIN seed_people AS people ON people.person = seed.person
JOIN public.registrations
    ON registrations.shift_id = shifts.shift_id
   AND registrations.user_id = people.user_id
   AND registrations.status = 'active'
LEFT JOIN seed_attendance_exceptions AS exception
    ON exception.event_key = seed.event_key AND exception.person = seed.person
ORDER BY registrations.registration_id;

COMMIT;
