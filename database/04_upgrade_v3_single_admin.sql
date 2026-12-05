-- =====================================================================
-- 04_upgrade_v3_single_admin.sql
-- Run this ONLY if you already ran the v3 01/02/03 scripts in Supabase
-- and want to enforce the single-admin rule without wiping existing data.
-- (For a fresh database, just run 01, 02, and 03 in order.)
-- =====================================================================

UPDATE staff
SET role = LOWER(TRIM(role)),
    username = LOWER(TRIM(username));

CREATE UNIQUE INDEX IF NOT EXISTS uq_single_admin
    ON staff ((LOWER(role)))
    WHERE LOWER(role) = 'admin';

CREATE OR REPLACE FUNCTION trg_fn_staff_single_admin_guard() RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF LOWER(OLD.role) = 'admin' THEN
            RAISE EXCEPTION 'The single admin account cannot be deleted';
        END IF;
        RETURN OLD;
    END IF;

    NEW.role := LOWER(TRIM(NEW.role));
    NEW.username := LOWER(TRIM(NEW.username));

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
        IF LOWER(OLD.role) = 'admin' AND NEW.status <> 'active' THEN
            RAISE EXCEPTION 'The single admin account cannot be deactivated';
        END IF;
        IF NEW.role = 'admin' AND LOWER(OLD.role) <> 'admin'
           AND EXISTS (SELECT 1 FROM staff WHERE LOWER(role) = 'admin' AND staff_id <> OLD.staff_id) THEN
            RAISE EXCEPTION 'Only one admin is allowed in the system';
        END IF;
    END IF;

    RETURN NEW;
END; $$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions;

DROP TRIGGER IF EXISTS trg_staff_single_admin_guard ON staff;
CREATE TRIGGER trg_staff_single_admin_guard BEFORE INSERT OR UPDATE OR DELETE ON staff
FOR EACH ROW EXECUTE FUNCTION trg_fn_staff_single_admin_guard();

CREATE OR REPLACE FUNCTION sp_login(p_username VARCHAR, p_password VARCHAR)
RETURNS TABLE (user_id INT, full_name VARCHAR, role VARCHAR)
SECURITY DEFINER SET search_path = public, extensions AS $$
BEGIN
    RETURN QUERY
    SELECT s.staff_id, s.full_name, s.role FROM staff s
    WHERE LOWER(s.username) = LOWER(TRIM(p_username)) AND s.status = 'active'
      AND s.password_hash = crypt(p_password, s.password_hash)
    UNION ALL
    SELECT d.doc_id, d.full_name, 'doctor'::VARCHAR FROM doctor d
    WHERE LOWER(d.username) = LOWER(TRIM(p_username)) AND d.status = 'active'
      AND d.password_hash = crypt(p_password, d.password_hash);
    IF NOT FOUND THEN RAISE EXCEPTION 'Wrong username or password'; END IF;
END; $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sp_create_staff(p_admin_id INT, p_name VARCHAR, p_role VARCHAR,
    p_shift VARCHAR, p_username VARCHAR, p_password VARCHAR)
RETURNS INT SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_id INT; v_user VARCHAR := LOWER(TRIM(p_username)); v_role VARCHAR := LOWER(TRIM(p_role));
BEGIN
    IF NOT fn_is_admin(p_admin_id) THEN RAISE EXCEPTION 'Only admin can create accounts'; END IF;
    IF v_role = 'admin' THEN RAISE EXCEPTION 'Only one admin is allowed in the system'; END IF;
    IF length(p_password) < 6 THEN RAISE EXCEPTION 'Password must be at least 6 characters'; END IF;
    IF EXISTS (SELECT 1 FROM doctor WHERE LOWER(username) = v_user)
       OR EXISTS (SELECT 1 FROM staff WHERE LOWER(username) = v_user) THEN
        RAISE EXCEPTION 'Username already taken';
    END IF;
    INSERT INTO staff (full_name, role, shift, username, password_hash)
    VALUES (trim(p_name), v_role, p_shift, v_user, crypt(p_password, gen_salt('bf')))
    RETURNING staff_id INTO v_id;
    RETURN v_id;
END; $$ LANGUAGE plpgsql;
