-- Removes the demo data that seed.sql added. Run it in the Supabase SQL
-- Editor. Safe to run more than once. It doesn't touch anyone else's
-- accounts or events.
--
-- What goes:
-- - the 20 demo people (ids 5eed0000-0000-4000-8000-0000000000NN), their
--   events, shifts and registrations, and their Supabase Auth accounts;
-- - registrations (and attendance) anyone else made on the demo events;
-- - the 20 demo locations, unless a shift that isn't demo data uses one.
--   Locations have no record of who added them, so a location with exactly
--   the same building and room that the team added itself, and that no shift
--   uses, is removed too.
--
-- Everything runs in one transaction: if any step fails, nothing is changed.

BEGIN;

CREATE TEMP TABLE seed_user_ids ON COMMIT DROP AS
SELECT ('5eed0000-0000-4000-8000-' || lpad(person::text, 12, '0'))::uuid AS user_id
FROM generate_series(1, 20) AS person;

-- Attendance blocks deleting its registration, so it goes first.
DELETE FROM public.attendance
WHERE registration_id IN (
    SELECT registrations.registration_id
    FROM public.registrations
    JOIN public.shifts USING (shift_id)
    JOIN public.events USING (event_id)
    WHERE registrations.user_id IN (SELECT user_id FROM seed_user_ids)
       OR events.organizer_id IN (SELECT user_id FROM seed_user_ids)
);

-- Deleting an event deletes its shifts and their registrations.
DELETE FROM public.events
WHERE organizer_id IN (SELECT user_id FROM seed_user_ids);

-- Deleting the Auth account deletes the public.users row and the person's
-- remaining registrations.
DELETE FROM auth.users WHERE id IN (SELECT user_id FROM seed_user_ids);
DELETE FROM public.users WHERE user_id IN (SELECT user_id FROM seed_user_ids);

DELETE FROM public.locations
WHERE (building, room_or_area) IN (VALUES
    ('Martin Luther King Jr. Library', 'Room 255'),
    ('Martin Luther King Jr. Library', '1st Floor Lobby'),
    ('Student Union', 'Ballroom A'),
    ('Student Union', 'Ballroom B'),
    ('Clark Hall', 'Room 118'),
    ('Engineering Building', 'Room 189'),
    ('Student Wellness Center', 'Multipurpose Room'),
    ('Sweeney Hall', 'Room 120'),
    ('Boccardo Business Complex', 'Room 102'),
    ('Duncan Hall', 'Room 135'),
    ('Washington Square Hall', 'Room 109'),
    ('Hugh Gillis Hall', 'Room 122'),
    ('MacQuarrie Hall', 'Room 222'),
    ('Dwight Bentel Hall', 'Room 133'),
    ('Spartan Recreation and Aquatic Center', 'Main Lobby'),
    ('Tower Hall', 'Tower Lawn'),
    ('Science Building', 'Room 142'),
    ('Dudley Moorhead Hall', 'Room 166'),
    ('Morris Dailey Auditorium', 'Main Hall'),
    ('Associated Students House', 'Main Room')
)
AND NOT EXISTS (SELECT 1 FROM public.shifts WHERE shifts.location_id = locations.location_id);

COMMIT;
