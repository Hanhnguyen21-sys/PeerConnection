# Peer Connections: Database Design

Peer Connections is a scheduling app for a campus peer-educator program. It has two main goals:

1. **Help supervisors staff outreach events.** Supervisors create events, split them into shifts at campus locations with a set capacity, record who attended, and see which shifts are short of people.
2. **Make it easy for peer educators to find shifts and sign up.** Educators browse open events, register or cancel in a few clicks, and see their attendance and credited hours. The app blocks double-booking, overlapping shifts and full shifts.

The data lives in a Supabase Postgres database (`public` schema), defined in [database/schema.sql](../database/schema.sql) and [database/create_user_trigger.sql](../database/create_user_trigger.sql). The `database/add_*.sql` files upgrade databases created from older versions of the schema. The FastAPI backend ([backend/app/routes](../backend/app/routes)) is the only thing that reads or writes these tables: Row Level Security is on for every table and no policies are defined, so the Supabase Data API can't touch them directly.

---

## 1. Schema diagram

```mermaid
erDiagram
    AUTH_USERS ||--|| USERS : "has profile"
    USERS ||--o{ EVENTS : "organizes (supervisor)"
    EVENTS ||--o{ SHIFTS : "is split into"
    LOCATIONS ||--o{ SHIFTS : "hosts"
    SHIFTS ||--o{ REGISTRATIONS : "receives"
    USERS ||--o{ REGISTRATIONS : "makes (peer educator)"
    REGISTRATIONS ||--o| ATTENDANCE : "is marked by"

    AUTH_USERS {
        uuid id PK "managed by Supabase Auth"
        text email
        jsonb raw_user_meta_data
    }
    USERS {
        uuid user_id PK, FK "= auth.users.id, ON DELETE CASCADE"
        text name "NOT NULL"
        text email UK "NOT NULL"
        text role "supervisor | peer_educator"
    }
    LOCATIONS {
        bigint location_id PK "identity"
        text building "NOT NULL"
        text room_or_area "NOT NULL"
        text directions "nullable"
        text map_url "nullable"
    }
    EVENTS {
        bigint event_id PK "identity"
        text title "NOT NULL"
        text description "default ''"
        boolean is_urgent "default false"
        text status "draft | published | cancelled"
        uuid organizer_id FK "-> users, NOT NULL"
        timestamptz created_at
        timestamptz updated_at
        timestamptz cancelled_at "nullable"
    }
    SHIFTS {
        bigint shift_id PK "identity"
        bigint event_id FK "-> events, ON DELETE CASCADE"
        bigint location_id FK "-> locations"
        date shift_date
        time start_time
        time end_time "CHECK end_time > start_time"
        int capacity "CHECK capacity > 0"
    }
    REGISTRATIONS {
        bigint registration_id PK "identity"
        bigint shift_id FK "-> shifts, ON DELETE CASCADE"
        uuid user_id FK "-> users, ON DELETE CASCADE"
        text status "active | cancelled"
        timestamptz created_at
        timestamptz cancelled_at "NULL unless cancelled"
    }
    ATTENDANCE {
        bigint attendance_id PK "identity"
        bigint registration_id FK, UK "-> registrations, ON DELETE RESTRICT"
        text participation_status "attended | absent"
        int credited_minutes "CHECK >= 0; 0 when absent"
    }
```

The diagram doesn't show the extra keys and indexes; they're listed below.

| Object | Definition | Purpose |
| --- | --- | --- |
| `locations` UNIQUE | `(building, room_or_area)` | No duplicate rooms |
| `registrations_one_active` | partial UNIQUE `(shift_id, user_id) WHERE status = 'active'` | One active sign-up per person per shift |
| `registrations_one_active_per_event` | TRIGGER `BEFORE INSERT OR UPDATE` on `registrations` | One active sign-up per person per event (looks up each registration's event through its shift) |
| `shifts_keep_event` | TRIGGER `BEFORE UPDATE OF event_id` on `shifts` | A shift never moves to another event |
| `registrations_user_id_idx` | INDEX `(user_id)` | Fast "My events" lookups |
| `registrations_cancelled_at_check` | CHECK `status = 'cancelled' OR cancelled_at IS NULL` | Active rows have no cancellation time |
| `attendance_registration_id_key` | UNIQUE `(registration_id)` | At most one attendance record per sign-up |
| `attendance_absent_no_minutes_check` | CHECK `participation_status = 'attended' OR credited_minutes = 0` | Absent means 0 credited minutes |

---

## 2. Main tables

| Table | One row is… | Primary key | Other keys and constraints |
| --- | --- | --- | --- |
| `users` | the profile of one person who has signed up | `user_id` (UUID, same value as `auth.users.id`) | `email` UNIQUE; `role` CHECK in (`supervisor`, `peer_educator`), default `peer_educator` |
| `locations` | one room or area on campus | `location_id` (identity) | UNIQUE `(building, room_or_area)` |
| `events` | one outreach activity, such as a tabling day or workshop | `event_id` (identity) | `status` CHECK in (`draft`, `published`, `cancelled`); `organizer_id` NOT NULL FK |
| `shifts` | one time slot of an event at one location | `shift_id` (identity) | CHECK `end_time > start_time`; CHECK `capacity > 0`; `event_id` can't change (trigger) |
| `registrations` | one peer educator signing up for one shift | `registration_id` (identity) | FK to `shifts` and `users`; partial UNIQUE index on active rows; one-per-event trigger; `cancelled_at` CHECK |
| `attendance` | whether one sign-up was attended, and the minutes credited | `attendance_id` (identity) | `registration_id` UNIQUE; status CHECK; minutes ≥ 0 and 0 when absent |

**Supporting objects**

- **`handle_new_user()` trigger** (`on_auth_user_created` on `auth.users`). When someone signs up through Supabase Auth, the trigger inserts the matching `public.users` row: name from the sign-up metadata, role `peer_educator`. Every account therefore has exactly one profile, and passwords never touch the app's tables.
- **Defaults and timestamps.** `created_at`/`updated_at` default to `now()`. The backend sets `updated_at` on every edit, `events.cancelled_at` when an event is cancelled, and `registrations.cancelled_at` when an educator cancels.
- **Campus time.** Shift dates and times are wall-clock values in `America/Los_Angeles` ([campus_time.py](../backend/app/campus_time.py)). The backend and frontend use the same rules to decide whether a shift has started or ended.

### Design choices worth noting

- **Events have no dates of their own.** An event's first, last and next dates come from its shifts (`MIN`/`MAX` over `shifts.shift_date`). Storing dates on `events` as well would create two copies that could disagree.
- **Counts are computed, not stored.** "Active registrations", "remaining spots", "understaffed shifts", "fill rate" and attendance totals are all calculated with `COUNT` / `SUM` over `registrations` and `attendance`. No counter column can drift out of sync.
- **Soft cancellation keeps history.** Cancelling a registration sets `status = 'cancelled'` and `cancelled_at`; the row is never deleted, and signing up again inserts a new row. Cancelling an event sets `events.status = 'cancelled'` and keeps its shifts and registrations.
- **Attendance is protected from accidental deletion.** `attendance.registration_id` is `ON DELETE RESTRICT`. Deleting a registration that has attendance is refused, and so is anything that would cascade to one: its shift, its event, or the person's account. Participation history can't be wiped by mistake.

---

## 3. Relationships and cardinalities

| Relationship | Cardinality | How it is enforced | Delete behaviour |
| --- | --- | --- | --- |
| `auth.users` → `users` | **1 : 1** | `users.user_id` is both PK and FK to `auth.users.id`; the trigger creates the row | Cascades, unless the person has attendance records (then it's refused, see above) |
| `users` (supervisor) → `events` | **1 : 0..N**. A supervisor organizes many events; each event has exactly one organizer | `events.organizer_id NOT NULL` FK | Restricted: a user who organizes events can't be deleted |
| `events` → `shifts` | **1 : 0..N** in the database; **1 : 1..N** in the app. The API rejects an event with no shifts | `shifts.event_id NOT NULL` FK | `ON DELETE CASCADE` (only draft events with no sign-ups can be deleted) |
| `locations` → `shifts` | **1 : 0..N**. A location hosts many shifts; each shift is at exactly one location | `shifts.location_id NOT NULL` FK | Restricted: a location in use can't be deleted |
| `shifts` → `registrations` | **1 : 0..N**, with at most `capacity` *active* rows (checked by the app under a row lock) | `registrations.shift_id NOT NULL` FK | `ON DELETE CASCADE` |
| `users` (peer educator) → `registrations` | **1 : 0..N**; at most **one active per event** | `registrations.user_id NOT NULL` FK + `registrations_one_active_per_event` | `ON DELETE CASCADE` |
| `registrations` → `attendance` | **1 : 0..1**. A sign-up is either unmarked or has exactly one record | `attendance.registration_id` NOT NULL + UNIQUE | `ON DELETE RESTRICT` |
| `users` ↔ `shifts` | **M : N**, resolved by the associative entity `registrations` | At most one active registration per (shift, user) | — |

`registrations` is a real entity with its own surrogate key, not just a link table, because one (user, shift) pair can have **several** rows over time: one active plus any number of cancelled ones. A composite PK `(shift_id, user_id)` couldn't store that history. That's why both uniqueness rules ignore cancelled rows. The surrogate key is also what `attendance` points to.

**Rules enforced in the database**

- One active registration per person per shift (partial unique index) and per event (the `registrations_one_active_per_event` trigger).
- A shift can't move to another event (the `shifts_keep_event` trigger), so a registration's event never changes underneath it.
- Cancellation time is set only for cancelled rows; absent means zero minutes; credited minutes are never negative (CHECK constraints).

**Rules enforced in the application layer.** These depend on other rows, on roles or on the current time, so a constraint can't express them:

- `events.organizer_id` must belong to a `supervisor`, and `registrations.user_id` to a `peer_educator` (`require_supervisor` / `require_peer_educator` in [permissions.py](../backend/app/permissions.py)).
- **Registration** ([registrations.py](../backend/app/routes/registrations.py)): there is no approval step. Active sign-ups never exceed `capacity`. An educator's shifts may not overlap across events. Sign-ups and cancellations close when the shift starts. Drafts are hidden, and cancelled events are closed.
- **Event editing** (`update_event`): a shift with active registrations can't be removed or moved to another date or time, and its capacity can't drop below its sign-up count. Cancelled events can't be edited.
- **Attendance** ([attendance.py](../backend/app/routes/attendance.py)): only supervisors record it, only for active registrations on published events, and only once the shift has started. `credited_minutes` defaults to the shift's length and can't exceed it.
- **Roles** ([users.py](../backend/app/routes/users.py)): supervisors can promote or demote others but never themselves. Someone with upcoming sign-ups must cancel them before becoming a supervisor.

**Concurrency.** Each write is one transaction that takes row locks in a fixed order, so concurrent requests can't break the rules and can't deadlock:

- **Sign-up:** user row `FOR NO KEY UPDATE` → event `FOR SHARE` → shift `FOR UPDATE`, and only then count active registrations. Two educators racing for the last spot run one after the other, and so do one educator's parallel sign-ups. The unique index and the one-per-event trigger are a backstop; a violation returns a clear 409 instead of a 500. The trigger locks the same user row, so it is race-safe even for writes that skip the API.
- **Role change:** locks both users' rows in `user_id` order. If two supervisors try to demote each other at the same moment, the second one fails, so at least one supervisor always remains.
- **Event edit:** locks the event `FOR UPDATE`. **Attendance:** locks the event `FOR SHARE` and the shift's registrations `FOR UPDATE`.

---

## 4. Normalization (BCNF)

A relation is in **Boyce–Codd Normal Form** when, for every non-trivial functional dependency X → Y, X is a superkey. **All six tables are in BCNF.** `registrations` used to store a copy of its shift's `event_id`; that copy was removed (§4.3).

### 4.1 From an unnormalized form to the final design

A naive single "sign-up sheet" relation would look like this:

```
SignUpSheet(event_title, description, organizer_name, organizer_email,
            shift_date, start_time, end_time, capacity,
            building, room_or_area, directions, map_url,
            educator_name, educator_email, signup_status,
            attended, credited_minutes)
```

It suffers from all three classic anomalies:

- **Update anomaly.** A room's directions repeat on every sign-up row for every shift held there. Changing them means updating many rows.
- **Insertion anomaly.** A location or an event can't be recorded until someone signs up.
- **Deletion anomaly.** Cancelling the only sign-up for a shift loses the shift's time and capacity.

Decomposing by functional dependency gives the six tables:

| Step | Dependency removed | Resulting table |
| --- | --- | --- |
| 1NF | Repeating group of shifts inside an event | `shifts`, one row per time slot, with `event_id` |
| 2NF / 3NF | `organizer_email → organizer_name`; `educator_email → educator_name` | `users`, referenced by `organizer_id` / `user_id` |
| 3NF | `(building, room_or_area) → directions, map_url` | `locations`, referenced by `location_id` |
| 3NF | `shift → event_title, description, …` | `events`, referenced by `shifts.event_id` |
| BCNF | Facts about a sign-up depend only on the sign-up itself | `registrations(shift_id, user_id, status, created_at, cancelled_at)` |
| BCNF | Attendance facts exist only for some sign-ups (would otherwise be NULL columns) | `attendance(registration_id, participation_status, credited_minutes)` |

### 4.2 Functional dependencies of each table

**`users(user_id, name, email, role)`**
- `user_id → name, email, role`
- `email → user_id, name, role` (email is UNIQUE, so it is a candidate key)

Both determinants are candidate keys, so the table is in **BCNF**.

**`locations(location_id, building, room_or_area, directions, map_url)`**
- `location_id → building, room_or_area, directions, map_url`
- `(building, room_or_area) → location_id, directions, map_url` (candidate key)

The table is in **BCNF**. Directions are per room, not per building, so `building → directions` doesn't hold and no `buildings` table is needed.

**`events(event_id, title, description, is_urgent, status, organizer_id, created_at, updated_at, cancelled_at)`**
- `event_id → every other attribute`

Titles aren't unique, and the organizer's name and email are joined from `users` rather than copied. The table is in **BCNF**.

**`shifts(shift_id, event_id, location_id, shift_date, start_time, end_time, capacity)`**
- `shift_id → every other attribute`

No event or location attributes are copied in. An event can run two shifts at the same time in two rooms, and a room hosts many events' shifts, so no other attribute combination determines anything. The table is in **BCNF**.

**`attendance(attendance_id, registration_id, participation_status, credited_minutes)`**
- `attendance_id → registration_id, participation_status, credited_minutes`
- `registration_id → attendance_id, participation_status, credited_minutes` (UNIQUE, so a candidate key)

Both determinants are keys, so the table is in **BCNF**. The shift's length, which caps `credited_minutes`, isn't stored here; it is computed from `shifts`. Keeping attendance in its own table, instead of nullable columns on `registrations`, means an unmarked sign-up simply has no row.

### 4.3 `registrations`

**`registrations(registration_id, shift_id, user_id, status, created_at, cancelled_at)`**
- `registration_id → shift_id, user_id, status, created_at, cancelled_at`

No other non-trivial dependency holds. A (shift, user) pair can have several rows over time (one active plus cancelled history), so `(shift_id, user_id)` determines nothing, and `status → cancelled_at` doesn't hold either: the CHECK only says active rows have no cancellation time. The only determinant is the key, so the table is in **BCNF**.

**How it got there.** An earlier version stored `event_id` in `registrations` too, so that a unique index on `(user_id, event_id)` could enforce "one active registration per person per event". That added `shift_id → event_id`, and `shift_id` isn't a key of `registrations`, so the table broke BCNF (and 3NF). [make_registrations_bcnf.sql](../database/make_registrations_bcnf.sql) removes the column, its composite foreign key and that index.

**Keeping the rule in the database.** A unique index can only cover one table, and this rule spans `registrations.user_id` and `shifts.event_id`. Two triggers enforce it instead:

- `registrations_one_active_per_event` runs before a registration is inserted, or its `shift_id`, `user_id` or `status` changes. It locks the user's row and refuses a second active registration in the same event (found through `shifts`). It raises a `unique_violation` named after the rule, so the API still answers 409. Because it takes the same user-row lock as the sign-up endpoint, two simultaneous sign-ups by one person run one after the other.
- `shifts_keep_event` stops a shift from moving to another event, which could otherwise give someone two active registrations in one event.

Triggers enforce rules without adding columns, so the schema stays in BCNF and the dependency stays enforced by the DBMS.

### 4.4 Values derived on purpose instead of stored

| Value shown in the UI | Derived from |
| --- | --- |
| Event first, last and next date | `MIN`/`MAX`/next upcoming `shifts.shift_date` |
| Sign-ups on a shift; remaining spots | `COUNT(registrations WHERE status='active')`; `capacity − that count` |
| Event total capacity; understaffed shifts | `SUM(shifts.capacity)`; shifts where active count < capacity |
| How many shifts use a location | `COUNT(shifts)` joined from `locations` |
| Shifts attended / absent, credited hours | `COUNT(*) FILTER (…)` and `SUM(credited_minutes)` over `attendance` |
| Default and maximum credited minutes | `end_time − start_time` of the shift |
| "Upcoming" / "in progress" / "past" | Shift date and times compared with the current campus time |

---

## 5. Main features and the tables behind them

| Feature | Who | Screen | API | Tables and SQL behaviour |
| --- | --- | --- | --- | --- |
| **Sign up / sign in** | Everyone | `/sign-up`, `/sign-in` | Supabase Auth + `GET /api/me` | Sign-up inserts into `auth.users`; the trigger creates `users` with role `peer_educator`. `/api/me` reads `users` to send the person to the right dashboard. |
| **Manage roles (People page)** | Supervisor | `/supervisor/people` | `GET /api/users`, `PUT /api/users/{id}/role` | Lists `users` with a count of upcoming active `registrations`, and updates `users.role` under row locks. The first supervisor is set once in the SQL Editor. |
| **Manage locations** | Supervisor | `/supervisor/locations` | `GET/POST/PUT /api/locations` | CRUD on `locations`. The unique key blocks duplicates; the API also compares case- and whitespace-insensitively. `LEFT JOIN shifts … COUNT` shows how many shifts use each place. |
| **Create an event with shifts** | Supervisor | `/supervisor/events/new` | `POST /api/events` | One transaction inserts an `events` row (`organizer_id` = current supervisor, status `published`) plus its `shifts`. Each shift must reference an existing location. |
| **Edit an event** | Supervisor | `/supervisor/events/:id/edit` | `PUT /api/events/{id}` | Updates `events`, then inserts, updates or deletes `shifts`. Shifts with active sign-ups can't be removed or moved, and their capacity can't drop below the sign-up count. |
| **Cancel / delete an event** | Supervisor | Event detail | `POST /api/events/{id}/cancel`, `DELETE /api/events/{id}` | Cancel sets `status='cancelled'` and `cancelled_at`, keeping shifts, sign-ups and attendance. Delete works only for drafts with no registration history. |
| **Events dashboard and participants** | Supervisor | `/supervisor`, event detail | `GET /api/events`, `GET /api/events/{id}/participants` | `events` with aggregated `shifts` and active `registrations`; participants are `registrations ⨝ shifts ⨝ users`. |
| **Record attendance** | Supervisor | Event detail → Attendance tab | `GET/PUT /api/shifts/{id}/attendance`, `PUT/DELETE /api/registrations/{id}/attendance` | A shift's roster is its active `registrations` ⨝ `users` ⟕ `attendance`. Saving inserts or updates `attendance` rows for the whole roster in one all-or-nothing transaction; "Not marked" deletes the row. |
| **Reports: staffing and participation** | Supervisor | `/supervisor/reports` | `GET /api/reports/staffing`, `GET /api/attendance/summary` | Staffing: published events' shifts in a date range with fill rate, open spots and understaffed shifts. Participation: per educator, shifts attended or absent and credited minutes, grouped over `attendance ⨝ registrations ⨝ shifts ⨝ users`. |
| **Explore events** | Peer educator | `/educator/events` | `GET /api/educator/events` | Published `events` with a shift that hasn't started, remaining spots per shift, location summary, and the educator's own sign-up. |
| **Event detail and eligibility** | Peer educator | `/educator/events/:id` | `GET /api/educator/events/{id}` | Each shift is labelled open, full, conflict, registered, already registered on another shift, closed or cancelled, from `shifts.capacity`, active `registrations` and the educator's other shifts. |
| **Register for a shift** | Peer educator | Event detail | `POST /api/shifts/{id}/registrations` | Locks user → event → shift, re-checks the rules, then inserts `registrations (shift_id, user_id)`. The partial unique index and the one-per-event trigger are the database backstop. |
| **My events, cancelling, and attendance history** | Peer educator | `/educator/my-events` | `GET /api/me/registrations`, `POST /api/registrations/{id}/cancel`, `GET /api/me/attendance` | Lists every registration with its attendance badge, grouped as upcoming, in progress, past, cancelled by you, or event cancelled. Cancelling sets `status='cancelled'` and `cancelled_at`. Totals for attended shifts and credited hours come from `attendance`. |

### User flow

```mermaid
flowchart TD
    A([Open the app]) --> B{Has an account?}
    B -- No --> C[Sign up<br/>name, email, password]
    C --> D[Trigger creates profile<br/>role = peer educator]
    D --> E
    B -- Yes --> E[Sign in<br/>Supabase issues a token]
    E --> F[Load profile<br/>GET /api/me reads role]
    F --> G{Role?}

    G -- Supervisor --> S1[Events dashboard]
    S1 --> S2[Manage locations<br/>add / edit]
    S2 --> S3[Create event<br/>title, shifts, room, capacity]
    S3 --> S4[Edit or cancel event<br/>sign-ups protected]
    S4 --> S5[Record attendance<br/>once the shift starts]
    S5 --> S6[View reports<br/>staffing and participation]
    S1 --> S7[People page<br/>change others' roles]

    G -- Peer educator --> P1[Explore events]
    P1 --> P2[Open an event<br/>spots left per shift]
    P2 --> P3{Can register?}
    P3 -- No --> P4[Reason shown<br/>full, overlap, closed,<br/>already in this event]
    P3 -- Yes --> P5[Register<br/>spot reserved instantly]
    P5 --> P6[My events]
    P6 --> P7[Cancel sign-up<br/>before shift starts]
    P6 --> P8[See attendance<br/>and credited hours]
```

### Primary features: adding, updating and deleting records

| Record | Add | Update | Delete |
| --- | --- | --- | --- |
| **Users** | Created automatically at sign-up (trigger) | Supervisors change other users' roles | Through Supabase Auth only; refused if the person has attendance history |
| **Locations** | Supervisors add rooms with optional directions and map link | Edit any field; every shift there sees the change | Not offered: a room in use is protected by its foreign key |
| **Events + shifts** | Created together in one form, published immediately | Edit title, urgency and shifts; booked shifts can't be moved, removed or shrunk below their sign-ups | **Cancel** keeps all history; only drafts with no sign-ups can be **deleted** |
| **Registrations** | Educators register with one click | **Cancel** (soft): status and `cancelled_at` set, spot freed | Never hard-deleted, kept as history |
| **Attendance** | Supervisors mark attended or absent, one shift's roster at a time | Change the mark or the credited minutes | "Not marked" removes the record |

**Unique features**

- **Rule checks with reasons.** Every shift tells the educator exactly why they can or can't join: open, full, overlapping another shift, already in this event, closed or cancelled. The same rules run again on the server when they register.
- **Safe under heavy demand.** Row locks and partial unique indexes mean two people can never take the last spot, and one person can never double-book, even with simultaneous clicks. Race tests cover this.
- **Nothing is lost.** Cancelled sign-ups and cancelled events stay as history, and the database refuses to delete anything that has attendance.
- **Credited hours.** Attendance defaults to the shift's length and adds up into per-person hours on Reports and My events.
- **Safe role changes.** Supervisors can't change their own role, and two supervisors demoting each other at once can't leave the program with none.
- **Campus time zone.** All "has it started?" logic uses Pacific time, identical on the frontend and backend.
- **Demo mode.** With `VITE_EVENTS_DATA_SOURCE=demo`, the whole UI runs on sample data in the browser, with no backend needed.

### How the design supports the features

1. **Shifts are their own table.** One event can span several days and rooms with a separate capacity for each, and educators sign up for one time slot, not a whole event.
2. **Locations are their own table.** Supervisors keep one list of rooms with directions and map links; editing a room updates every shift there.
3. **Registrations are history, not a flag.** Soft cancellation and the partial unique indexes give "one active sign-up per shift and per event" while keeping every past sign-up for reports.
4. **Attendance hangs off the registration.** It records who actually came and how many minutes they earned, without NULL columns for unmarked sign-ups, and `ON DELETE RESTRICT` keeps that history safe.
5. **Status columns drive visibility.** `events.status` hides drafts, keeps cancelled events out of the staffing report, and closes sign-ups and attendance. `registrations.status` decides what counts toward capacity and who appears on a roster.
6. **Counts are derived.** Fill rates, remaining spots and credited hours are always correct because they're computed when read.

---

## 6. Performance and scalability

**What the current design does**

- **Indexed lookups.** Every lookup by ID uses a primary-key index. The unique keys on `users.email`, `locations(building, room_or_area)` and `attendance.registration_id` are indexes too, and `registrations_user_id_idx` serves "My events" and the People page.
- **The capacity check is served by an index.** The most frequent query counts active sign-ups per shift: `WHERE shift_id = ? AND status = 'active'`. That matches the partial index `registrations_one_active`, which stays small because cancelled rows aren't in it.
- **Aggregation happens in the database.** Sign-up counts, distinct educators, attendance totals (`COUNT(*) FILTER`, `SUM`) and shifts per location are computed in SQL, not by pulling rows into Python.
- **No N+1 queries.** Shifts and locations for a whole list of events are loaded in one query each with `WHERE … = ANY(%s)`. A shift's attendance roster is saved in one request and one transaction.
- **Short transactions with narrow locks.** Each request is one transaction that locks only the rows it touches. Sign-ups for different shifts run in parallel, and `FOR NO KEY UPDATE` on the user row doesn't block foreign-key checks from other inserts.
- **A stateless API.** The backend keeps no session state; identity comes from the bearer token on each request. More backend instances can run behind a load balancer, and Supabase's managed Postgres can be resized.
- **A lighter frontend.** Vite builds a production bundle, and every dashboard page is lazy-loaded, so users download only the screens they open.
- **Tested under concurrency.** The backend test suite (§7) includes race tests that run parallel sign-ups, role changes and attendance saves against a real Postgres server.

**Known limits and the next steps if usage grows**

| Limit today | Effect at scale | Suggested fix |
| --- | --- | --- |
| No index on `shifts(event_id)`, `shifts(location_id)` or `shifts(shift_date)`; Postgres doesn't create FK indexes automatically | Event pages, the locations list and date-range reports scan the whole `shifts` table once it grows | Add a `CREATE INDEX` for each |
| `get_connection()` opens a new Postgres connection on every request | Connection setup adds latency, and Supabase caps the number of connections | Use `psycopg_pool` or Supabase's connection pooler |
| Every request calls Supabase `/auth/v1/user` to verify the token | One extra network round trip per API call | Verify the JWT signature locally against Supabase's JWKS keys |
| Lists aren't paginated, and the educator "explore" date and availability filters run in Python | Responses grow with the number of events | Add paging and move the filters into SQL |

At the scale of one campus program (hundreds of educators, a few thousand shifts a term), the current design is comfortably fast. The table lists the inexpensive changes to make before scaling further.

---

## 7. Security, testing and accessibility

### Security measures

**Authentication**
- **Supabase Auth** handles sign-up and sign-in. Passwords are hashed and stored by Supabase in `auth.users` and never reach the app's tables or the backend.
- Every API endpoint except `/api/health` requires `Authorization: Bearer <access token>`. The backend checks the token with Supabase on each request (`get_authenticated_user_id` in [auth.py](../backend/app/auth.py)). A missing, expired or invalid token returns **401**.

**Authorization**
- Roles are enforced **on the server**: every supervisor endpoint calls `require_supervisor` and every educator endpoint calls `require_peer_educator`, reading `users.role` from the database. The frontend route guards only decide which screens to show.
- **Role changes are controlled.**
  - Sign-up never takes a role; everyone starts as a peer educator.
  - Only a supervisor can change roles, and never their own, so nobody can lock themselves out.
  - Row locks guarantee at least one supervisor always remains.
  - The very first supervisor is set once in the SQL Editor.
- **Ownership.** Educator endpoints never accept a `user_id`; the user always comes from the token. Cancelling someone else's registration returns **404**, so it looks the same as a missing one and IDs can't be probed. Educators can read their own attendance but never change it.

**Database protection**
- **Row Level Security** is enabled on every table with no policies, so the public Supabase key can't read or write data through the Data API; only the backend can.
- **Parameterized queries** are used throughout (psycopg placeholders), which prevents SQL injection. User search also escapes `%` and `_` wildcards and rejects NUL characters.
- The connection to Postgres uses **TLS** (`sslmode=require` by default).
- The sign-up trigger runs as `SECURITY DEFINER` with `SET search_path = ''`, which blocks search-path hijacking.
- **Constraints back up the API.** CHECK, UNIQUE, partial unique and foreign-key constraints, including `ON DELETE RESTRICT` on attendance, stop bad or orphaned data even if a code path misses a check.
- The upgrade script `add_registration_rules_and_attendance.sql` runs as **one transaction**. If existing data breaks the new rules, it stops before changing anything.

**Input and output safety**
- All input is validated on the server, not only in the browser: lengths, dates, times, capacity, credited minutes, roles, and that referenced rows exist. Bad values come back as per-field messages.
- Map links must be `http://` or `https://`, which prevents `javascript:` links. React escapes all rendered text, and the code never uses `dangerouslySetInnerHTML`.

**Configuration**
- CORS allows only the frontend's origin.
- Secrets live in git-ignored `.env` files.
- The CI workflow runs with read-only repository permissions and needs no secrets.

**Known gaps**
- For production, add the deployed site's address to the CORS list (it's `http://localhost:5173` today).
- Supabase's own minimum password length applies alongside the client-side 6-character check.

### Testing

[backend/tests](../backend/tests) has about 160 pytest tests, run automatically by GitHub Actions ([backend-tests.yml](../.github/workflows/backend-tests.yml)) on every push to `main` and every pull request. Each run starts a throwaway PostgreSQL server, loads `database/*.sql`, and never touches Supabase. The suites cover:

- registration rules and attendance
- role changes
- educator browsing
- campus-time logic
- concurrency races
- the upgrade scripts on older schemas
- matching behaviour between the backend and the frontend's rules

### Accessibility features

The frontend follows WCAG and WAI-ARIA practices:

- **Labelled forms.** Every input has a `<label htmlFor>`, and search boxes have visually hidden labels. Errors are linked to their field with `aria-invalid` and `aria-describedby` (including each row of the attendance roster). On submit, focus moves to the first invalid field.
- **Announcements for screen readers.** Loading, success and error messages use `role="status"` and `role="alert"`, with `aria-live` and `aria-busy` where content updates, for example the attendance save summary and the People page results.
- **Accessible dialogs.** `Modal.jsx` is built on the native `<dialog>`: focus stays inside, **Escape** closes it, and focus returns to the button that opened it.
- **Keyboard support.** Tabs (including the event's Attendance tab) follow the WAI-ARIA tabs pattern with **Arrow**, **Home** and **End** keys. Every action is a real `<button>` or link, and a visible 3px `:focus-visible` outline shows where focus is.
- **Clear semantics.** Navigation marks the current page with `aria-current`, toggles use `aria-pressed`, and decorative icons use `aria-hidden`. Landmarks (`main`, `header`, `role="search"`, `role="region"`) make pages easy to navigate.
- **Reduced motion.** A `prefers-reduced-motion` media query turns off animations and transitions.
- **Plain-language feedback.** Errors explain what to do next, for example: "This shift overlaps your registration for … on Tue, Dec 2, 10:00 AM – 12:00 PM PT". Times always show the campus time zone.
