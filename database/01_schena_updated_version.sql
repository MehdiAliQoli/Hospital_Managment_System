
-- =====================================================================
-- 01_schema.sql  -  Hospital OPD System (v2: Doctor / Receptionist / Admin)
-- Run first in Supabase SQL Editor.
-- =====================================================================

-- pgcrypto gives crypt() / gen_salt() to store passwords as hashes.
-- (Supabase already keeps extensions in the "extensions" schema.)
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

CREATE TABLE department (
    dept_id    SERIAL PRIMARY KEY,
    dept_name  VARCHAR(100) NOT NULL UNIQUE
);
a
CREATE TABLE patient (
    mr_no           SERIAL PRIMARY KEY,
    full_name       VARCHAR(100) NOT NULL,
    age             INT CHECK (age BETWEEN 0 AND 130),
    marital_status  VARCHAR(20) CHECK (marital_status IN ('single','married','widowed','divorced')),
    guardian        VARCHAR(100),
    phone           VARCHAR(20),
    is_dummy        BOOLEAN NOT NULL DEFAULT FALSE,   -- placeholder patient used to reserve emergency slots
    created_at      TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- CHANGE: doctor now has a login (username + password_hash)
CREATE TABLE doctor (
    doc_id            SERIAL PRIMARY KEY,
    full_name         VARCHAR(100) NOT NULL,
    qualification     VARCHAR(100),
    exp_years         INT CHECK (exp_years >= 0),
    consultation_fee  NUMERIC(10,2) NOT NULL CHECK (consultation_fee >= 0),
    status            VARCHAR(10) NOT NULL DEFAULT 'active' CHECK (status IN ('active','inactive')),
    dept_id           INT NOT NULL REFERENCES department(dept_id),
    username          VARCHAR(50) NOT NULL UNIQUE,
    password_hash     TEXT NOT NULL
);

-- CHANGE: staff role is receptionist or admin; login + status added
CREATE TABLE staff (
    staff_id       SERIAL PRIMARY KEY,
    full_name      VARCHAR(100) NOT NULL,
    role           VARCHAR(20) NOT NULL CHECK (role IN ('receptionist','admin')),
    shift          VARCHAR(10) CHECK (shift IN ('morning','evening')),
    username       VARCHAR(50) NOT NULL UNIQUE,
    password_hash  TEXT NOT NULL,
    status         VARCHAR(10) NOT NULL DEFAULT 'active' CHECK (status IN ('active','inactive'))
);

-- Enforce that at most ONE admin can exist in the entire system
CREATE UNIQUE INDEX uq_single_admin
    ON staff ((LOWER(role)))
    WHERE LOWER(role) = 'admin';

CREATE TABLE schedule (
    schedule_id   SERIAL PRIMARY KEY,
    doc_id        INT NOT NULL REFERENCES doctor(doc_id),
    session_date  DATE NOT NULL,
    shift         VARCHAR(10) NOT NULL CHECK (shift IN ('morning','evening')),
    start_time    TIME NOT NULL,
    end_time      TIME NOT NULL,
    max_patient   INT NOT NULL CHECK (max_patient > 0),
    status        VARCHAR(10) NOT NULL DEFAULT 'active' CHECK (status IN ('active','cancelled')),
    cancel_reason TEXT,                           -- e.g. 'Doctor emergency' (filled when cancelled)
    CHECK (end_time > start_time),
    UNIQUE (doc_id, session_date, shift)          -- one session per doctor per shift per day
);

-- is_dummy_slot = TRUE  -> slot reserved by a dummy patient for emergencies
-- override_reason set   -> extra patient added beyond max_patient
-- status flow: booked (unpaid) -> confirmed (paid) -> completed (visit done)
--              booked / confirmed -> cancelled
CREATE TABLE appointment (
    appointment_id   SERIAL PRIMARY KEY,
    schedule_id      INT NOT NULL REFERENCES schedule(schedule_id),
    mr_no            INT NOT NULL REFERENCES patient(mr_no),
    staff_id         INT NOT NULL REFERENCES staff(staff_id),       -- registered by
    slot_no          INT NOT NULL CHECK (slot_no > 0),
    booking_type     VARCHAR(10) NOT NULL DEFAULT 'walk-in' CHECK (booking_type IN ('walk-in','phone','emergency')),
    is_dummy_slot    BOOLEAN NOT NULL DEFAULT FALSE,
    status           VARCHAR(10) NOT NULL DEFAULT 'booked'
                     CHECK (status IN ('booked','confirmed','completed','cancelled','on_hold')),
                     -- on_hold = session was cancelled and no free session was found; waiting for reschedule
    override_reason      TEXT,
    followup_of_visit_id INT,
    rescheduled_from     INT REFERENCES schedule(schedule_id),    -- original session if moved          -- FK to visit (added below); set automatically for a free follow-up
    created_at           TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (schedule_id, slot_no)
);

CREATE TABLE visit (
    visit_id           SERIAL PRIMARY KEY,
    appt_id            INT NOT NULL UNIQUE REFERENCES appointment(appointment_id),
    visit_date         DATE NOT NULL DEFAULT CURRENT_DATE,
    visit_type         VARCHAR(10) NOT NULL DEFAULT 'new' CHECK (visit_type IN ('new','follow-up')),
    diagnosis          TEXT NOT NULL,
    prescription_text  TEXT,
    report_notes       TEXT,
    follow_up_by       DATE,
    updated_at         TIMESTAMP,                            -- edit log: when last edited
    updated_by         INT REFERENCES doctor(doc_id),        -- edit log: who edited
    edit_count         INT NOT NULL DEFAULT 0                -- edit log: how many times
);

-- CHANGE: payment now belongs to the APPOINTMENT (paid at reception before
-- seeing the doctor), not to the visit.
CREATE TABLE payment (
    payment_id   SERIAL PRIMARY KEY,
    appt_id      INT NOT NULL UNIQUE REFERENCES appointment(appointment_id),
    staff_id     INT NOT NULL REFERENCES staff(staff_id),          -- confirmed by
    amount       NUMERIC(10,2) NOT NULL CHECK (amount >= 0),
    payer_type   VARCHAR(10) NOT NULL DEFAULT 'self' CHECK (payer_type IN ('self','panel','free','followup')),
    status       VARCHAR(10) NOT NULL DEFAULT 'paid' CHECK (status IN ('paid','reversed')),
    paid_at      TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    reversed_by  INT REFERENCES staff(staff_id),
    reversed_at  TIMESTAMP
);

-- appointment.followup_of_visit_id -> visit  (added here because VISIT is created after APPOINTMENT)
-- = the earlier visit whose follow-up date makes this appointment free
ALTER TABLE appointment
    ADD CONSTRAINT fk_appointment_followup_visit
    FOREIGN KEY (followup_of_visit_id) REFERENCES visit(visit_id);

-- permanent audit log of every visit edit (old and new values)
CREATE TABLE visit_edit_history (
    history_id        SERIAL PRIMARY KEY,
    visit_id          INT NOT NULL REFERENCES visit(visit_id) ON DELETE CASCADE,
    edited_by         INT NOT NULL REFERENCES doctor(doc_id),
    edited_at         TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    old_visit_type    VARCHAR(10),
    new_visit_type    VARCHAR(10),
    old_diagnosis     TEXT,
    new_diagnosis     TEXT,
    old_prescription  TEXT,
    new_prescription  TEXT,
    old_report_notes  TEXT,
    new_report_notes  TEXT,
    old_follow_up_by  DATE,
    new_follow_up_by  DATE
);
