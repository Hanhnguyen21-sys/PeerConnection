-- Put registrations in BCNF. Run once in the Supabase SQL Editor, after
-- add_registration_rules_and_attendance.sql. Safe to run more than once, and
-- safe on databases created from the current schema.sql.
--
-- add_registration_rules_and_attendance.sql copied each shift's event_id into
-- registrations so a unique index could enforce "one active registration per
-- user per event". That made shift_id -> event_id a dependency inside
-- registrations whose left side isn't a key, which breaks BCNF. This file
-- removes the copy and enforces the same rule with a trigger instead.
--
-- Everything runs in one transaction: if any step fails, nothing is changed.

BEGIN;

-- The old index, the composite foreign key and the column go together.
DROP INDEX IF EXISTS public.registrations_one_active_per_event;
ALTER TABLE public.registrations DROP CONSTRAINT IF EXISTS registrations_shift_event_fkey;
ALTER TABLE public.registrations DROP COLUMN IF EXISTS event_id;

-- Only existed as the target of the composite foreign key.
ALTER TABLE public.shifts DROP CONSTRAINT IF EXISTS shifts_shift_id_event_id_key;

-- One active registration per user per event (on any one of its shifts).
-- The rule spans registrations and shifts, so a unique index can't express it
-- without copying event_id into registrations (which would break BCNF).
-- This trigger enforces it instead. It locks the user's row first, so two
-- sign-ups by the same person run one at a time and the second one sees the
-- first. The error is a unique_violation named like the old index.
CREATE OR REPLACE FUNCTION public.registrations_one_active_per_event()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    IF NEW.status <> 'active' THEN
        RETURN NEW;
    END IF;

    PERFORM 1 FROM public.users WHERE user_id = NEW.user_id FOR NO KEY UPDATE;

    IF EXISTS (
        SELECT 1
        FROM public.registrations AS other
        JOIN public.shifts AS other_shift ON other_shift.shift_id = other.shift_id
        JOIN public.shifts AS new_shift ON new_shift.shift_id = NEW.shift_id
        WHERE other.user_id = NEW.user_id
          AND other.status = 'active'
          AND other.registration_id <> NEW.registration_id
          AND other_shift.event_id = new_shift.event_id
    ) THEN
        RAISE EXCEPTION 'User % already has an active registration in this event.', NEW.user_id
            USING ERRCODE = 'unique_violation',
                  CONSTRAINT = 'registrations_one_active_per_event';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS registrations_one_active_per_event ON public.registrations;
CREATE TRIGGER registrations_one_active_per_event
    BEFORE INSERT OR UPDATE OF shift_id, user_id, status ON public.registrations
    FOR EACH ROW EXECUTE FUNCTION public.registrations_one_active_per_event();

-- A shift never moves to another event. The rule above looks up each
-- registration's event through its shift, so moving a shift could otherwise
-- give someone two active registrations in one event.
CREATE OR REPLACE FUNCTION public.shifts_keep_event()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    IF NEW.event_id IS DISTINCT FROM OLD.event_id THEN
        RAISE EXCEPTION 'A shift can''t be moved to another event.'
            USING ERRCODE = 'check_violation',
                  CONSTRAINT = 'shifts_keep_event';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS shifts_keep_event ON public.shifts;
CREATE TRIGGER shifts_keep_event
    BEFORE UPDATE OF event_id ON public.shifts
    FOR EACH ROW EXECUTE FUNCTION public.shifts_keep_event();

COMMIT;
