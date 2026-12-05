-- =====================================================================
-- 04_upgrade_auth.sql
-- Run this ONLY if you ALREADY created the database from the older
-- 01/02/03 scripts and want to upgrade to single-admin + login auth
-- without wiping existing data.
-- (For a fresh database, just run 01, 02, and 03 in order.)
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- 1. Add password_hash to existing staff table and populate default passwords
ALTER TABLE staff ADD COLUMN IF NOT EXISTS password_hash TEXT;

UPDATE staff
SET role = LOWER(TRIM(role)),
    username = LOWER(TRIM(username));

-- Set sample/default passwords for existing rows that don't have one yet
UPDATE staff
SET password_hash = CASE
    WHEN username = 'usman' OR role = 'admin' THEN crypt('admin123', gen_salt('bf'))
    WHEN username = 'hamza' THEN crypt('hamza123', gen_salt('bf'))
    WHEN username = 'fatima' THEN crypt('fatima123', gen_salt('bf'))
    ELSE crypt('staff123', gen_salt('bf'))
END
WHERE password_hash IS NULL;

ALTER TABLE staff ALTER COLUMN password_hash SET NOT NULL;

-- 2. Enforce at most ONE admin in the system
--    (Note: if you already inserted multiple admins manually, delete/demote extras first.)
CREATE UNIQUE INDEX IF NOT EXISTS uq_single_admin
    ON staff ((LOWER(role)))
    WHERE LOWER(role) = 'admin';

-- 3. Create staff_session table
CREATE TABLE IF NOT EXISTS staff_session (
    token       TEXT PRIMARY KEY,
    staff_id    INT NOT NULL REFERENCES staff(staff_id) ON DELETE CASCADE,
    created_at  TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    expires_at  TIMESTAMP NOT NULL DEFAULT (CURRENT_TIMESTAMP + INTERVAL '12 hours')
);

-- 4. Single-admin guard trigger
CREATE OR REPLACE FUNCTION trg_fn_staff_single_admin_guard()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF LOWER(OLD.role) = 'admin' THEN
            RAISE EXCEPTION 'The single admin account cannot be deleted';
        END IF;
        RETURN OLD;
    END IF;

    NEW.role := LOWER(TRIM(NEW.role));
    NEW.username := LOWER(TRIM(NEW.username));

    IF NEW.role = '' THEN
        RAISE EXCEPTION 'Staff role is required';
    END IF;
    IF NEW.username = '' THEN
        RAISE EXCEPTION 'Username is required';
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.role = 'admin' AND EXISTS (SELECT 1 FROM staff WHERE LOWER(role) = 'admin') THEN
            RAISE EXCEPTION 'Only one admin is allowed in the system';
        END IF;
    ELSIF TG_OP = 'UPDATE' THEN
        IF LOWER(OLD.role) = 'admin' AND NEW.role <> 'admin' THEN
            RAISE EXCEPTION 'The single admin role cannot be removed or downgraded';
        END IF;
        IF NEW.role = 'admin' AND LOWER(OLD.role) <> 'admin'
           AND EXISTS (SELECT 1 FROM staff WHERE LOWER(role) = 'admin' AND staff_id <> OLD.staff_id) THEN
            RAISE EXCEPTION 'Only one admin is allowed in the system';
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_staff_single_admin_guard ON staff;
CREATE TRIGGER trg_staff_single_admin_guard
BEFORE INSERT OR UPDATE OR DELETE ON staff
FOR EACH ROW EXECUTE FUNCTION trg_fn_staff_single_admin_guard();

-- 5. Auth & Admin-only Staff RPCs
CREATE OR REPLACE FUNCTION sp_login(p_username VARCHAR, p_password TEXT)
RETURNS TABLE (
    staff_id       INT,
    full_name      VARCHAR,
    role           VARCHAR,
    shift          VARCHAR,
    username       VARCHAR,
    session_token  TEXT
)
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_staff  staff%ROWTYPE;
    v_token  TEXT;
BEGIN
    IF p_username IS NULL OR trim(p_username) = '' OR p_password IS NULL OR p_password = '' THEN
        RAISE EXCEPTION 'Username and password are required';
    END IF;

    SELECT * INTO v_staff
    FROM staff s
    WHERE LOWER(s.username) = LOWER(TRIM(p_username));

    IF NOT FOUND OR v_staff.password_hash <> crypt(p_password, v_staff.password_hash) THEN
        RAISE EXCEPTION 'Invalid username or password';
    END IF;

    DELETE FROM staff_session WHERE expires_at < CURRENT_TIMESTAMP;

    v_token := encode(gen_random_bytes(32), 'hex');
    INSERT INTO staff_session (token, staff_id) VALUES (v_token, v_staff.staff_id);

    RETURN QUERY
    SELECT v_staff.staff_id, v_staff.full_name, v_staff.role, v_staff.shift, v_staff.username, v_token;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sp_validate_session(p_session_token TEXT)
RETURNS TABLE (
    staff_id   INT,
    full_name  VARCHAR,
    role       VARCHAR,
    shift      VARCHAR,
    username   VARCHAR
)
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
    IF p_session_token IS NULL OR trim(p_session_token) = '' THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT st.staff_id, st.full_name, st.role, st.shift, st.username
    FROM staff_session ss
    JOIN staff st ON st.staff_id = ss.staff_id
    WHERE ss.token = p_session_token
      AND ss.expires_at > CURRENT_TIMESTAMP;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sp_logout(p_session_token TEXT)
RETURNS VOID
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
    DELETE FROM staff_session WHERE token = p_session_token;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_require_admin(p_session_token TEXT)
RETURNS INT
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_staff_id  INT;
    v_role      VARCHAR;
BEGIN
    IF p_session_token IS NULL OR trim(p_session_token) = '' THEN
        RAISE EXCEPTION 'Session expired or invalid. Please log in again.';
    END IF;

    SELECT st.staff_id, st.role INTO v_staff_id, v_role
    FROM staff_session ss
    JOIN staff st ON st.staff_id = ss.staff_id
    WHERE ss.token = p_session_token
      AND ss.expires_at > CURRENT_TIMESTAMP;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Session expired or invalid. Please log in again.';
    END IF;

    IF LOWER(v_role) <> 'admin' THEN
        RAISE EXCEPTION 'Unauthorized: only the admin can manage staff';
    END IF;

    RETURN v_staff_id;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sp_list_staff(p_session_token TEXT)
RETURNS TABLE (
    staff_id   INT,
    full_name  VARCHAR,
    role       VARCHAR,
    shift      VARCHAR,
    username   VARCHAR
)
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
    PERFORM fn_require_admin(p_session_token);

    RETURN QUERY
    SELECT st.staff_id, st.full_name, st.role, st.shift, st.username
    FROM staff st
    ORDER BY st.staff_id;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sp_add_staff(
    p_session_token  TEXT,
    p_full_name      VARCHAR,
    p_role           VARCHAR,
    p_shift          VARCHAR,
    p_username       VARCHAR,
    p_password       TEXT
)
RETURNS INT
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE v_id INT;
BEGIN
    PERFORM fn_require_admin(p_session_token);

    IF p_full_name IS NULL OR trim(p_full_name) = '' THEN
        RAISE EXCEPTION 'Full name is required';
    END IF;
    IF p_username IS NULL OR trim(p_username) = '' THEN
        RAISE EXCEPTION 'Username is required';
    END IF;
    IF p_password IS NULL OR length(trim(p_password)) < 4 THEN
        RAISE EXCEPTION 'Password must be at least 4 characters';
    END IF;
    IF LOWER(TRIM(p_role)) = 'admin' THEN
        RAISE EXCEPTION 'Only one admin is allowed in the system';
    END IF;

    INSERT INTO staff (full_name, role, shift, username, password_hash)
    VALUES (trim(p_full_name), LOWER(TRIM(p_role)), NULLIF(trim(p_shift), ''), LOWER(TRIM(p_username)), crypt(p_password, gen_salt('bf')))
    RETURNING staff_id INTO v_id;

    RETURN v_id;
EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Username "%" is already taken', LOWER(TRIM(p_username));
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sp_delete_staff(p_session_token TEXT, p_target_staff_id INT)
RETURNS VOID
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
    PERFORM fn_require_admin(p_session_token);

    DELETE FROM staff WHERE staff_id = p_target_staff_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Staff member % not found', p_target_staff_id;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- 6. Lock down staff & staff_session tables from direct anon access
ALTER TABLE staff ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS demo_all ON staff;
ALTER TABLE staff_session ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS demo_all ON staff_session;

REVOKE ALL ON staff, staff_session FROM anon;
GRANT SELECT ON v_appointment_details, v_schedule_availability, v_payment_details TO anon;
GRANT EXECUTE ON FUNCTION
    sp_login(VARCHAR, TEXT),
    sp_validate_session(TEXT),
    sp_logout(TEXT),
    sp_list_staff(TEXT),
    sp_add_staff(TEXT, VARCHAR, VARCHAR, VARCHAR, VARCHAR, TEXT),
    sp_delete_staff(TEXT, INT)
TO anon;
REVOKE ALL ON FUNCTION fn_require_admin(TEXT) FROM PUBLIC, anon;
