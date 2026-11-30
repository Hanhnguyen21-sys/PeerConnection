-- Users
CREATE TABLE public.users (
    user_id UUID PRIMARY KEY
        REFERENCES auth.users(id) ON DELETE CASCADE,

    name TEXT NOT NULL,

    email TEXT NOT NULL UNIQUE,

    role TEXT NOT NULL DEFAULT 'peer_educator'
        CHECK (role IN ('supervisor', 'peer_educator'))
);

-- Block Data API access
ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;


-- Locations 
CREATE TABLE public.locations (
    location_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    building TEXT NOT NULL,
    room_or_area TEXT NOT NULL,
    directions TEXT,
    map_url TEXT,

    UNIQUE (building, room_or_area)
);

ALTER TABLE public.locations ENABLE ROW LEVEL SECURITY;

-- Events
CREATE TABLE public.events (
    event_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    is_urgent BOOLEAN NOT NULL DEFAULT false,
    status TEXT NOT NULL DEFAULT 'published'
        CONSTRAINT events_status_check
        CHECK (status IN ('draft', 'published', 'cancelled')),
    organizer_id UUID NOT NULL
        REFERENCES public.users(user_id),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    cancelled_at TIMESTAMPTZ
);

ALTER TABLE public.events ENABLE ROW LEVEL SECURITY;

-- Shifts
CREATE TABLE public.shifts (
    shift_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_id BIGINT NOT NULL
        REFERENCES public.events(event_id) ON DELETE CASCADE,
    location_id BIGINT NOT NULL
        REFERENCES public.locations(location_id),
    shift_date DATE NOT NULL,
    start_time TIME NOT NULL,
    end_time TIME NOT NULL,
    capacity INTEGER NOT NULL,

    CHECK (end_time > start_time),
    CHECK (capacity > 0)
);

ALTER TABLE public.shifts ENABLE ROW LEVEL SECURITY;

-- Registrations
-- In BCNF: every column depends only on registration_id. The event is not
-- copied here; it is reached through the shift (shift_id -> shifts.event_id).
CREATE TABLE public.registrations (
    registration_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    shift_id BIGINT NOT NULL
        REFERENCES public.shifts(shift_id) ON DELETE CASCADE,
    user_id UUID NOT NULL
        REFERENCES public.users(user_id) ON DELETE CASCADE,
    status TEXT NOT NULL DEFAULT 'active'
        CHECK (status IN ('active', 'cancelled')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    cancelled_at TIMESTAMPTZ,

    -- Active registrations have no cancellation time.
    CONSTRAINT registrations_cancelled_at_check
        CHECK (status = 'cancelled' OR cancelled_at IS NULL)
);

-- One active registration per user per shift
CREATE UNIQUE INDEX registrations_one_active
    ON public.registrations (shift_id, user_id) WHERE status = 'active';

CREATE INDEX registrations_user_id_idx
    ON public.registrations (user_id);

ALTER TABLE public.registrations ENABLE ROW LEVEL SECURITY;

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

CREATE TRIGGER shifts_keep_event
    BEFORE UPDATE OF event_id ON public.shifts
    FOR EACH ROW EXECUTE FUNCTION public.shifts_keep_event();

-- Attendance: at most one record per registration
CREATE TABLE public.attendance (
    attendance_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    -- RESTRICT: a registration with attendance can't be deleted (nor its shift
    -- or user), so participation history is never lost by accident.
    registration_id BIGINT NOT NULL
        CONSTRAINT attendance_registration_id_key UNIQUE
        REFERENCES public.registrations(registration_id) ON DELETE RESTRICT,
    participation_status TEXT NOT NULL
        CONSTRAINT attendance_participation_status_check
        CHECK (participation_status IN ('attended', 'absent')),
    credited_minutes INTEGER NOT NULL DEFAULT 0
        CONSTRAINT attendance_credited_minutes_check
        CHECK (credited_minutes >= 0),

    -- Absent participants aren't credited any minutes.
    CONSTRAINT attendance_absent_no_minutes_check
        CHECK (participation_status = 'attended' OR credited_minutes = 0)
);

ALTER TABLE public.attendance ENABLE ROW LEVEL SECURITY;
