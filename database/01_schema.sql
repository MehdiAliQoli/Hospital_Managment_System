-- Hospital OPD Appointment System - PostgreSQL schema

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE department (
    dept_id     SERIAL PRIMARY KEY,
    dept_name   VARCHAR(100) NOT NULL UNIQUE
);

CREATE TABLE patient (
    mr_no           SERIAL PRIMARY KEY,
    full_name       VARCHAR(100) NOT NULL,
    age             INT CHECK (age >= 0),
    marital_status  VARCHAR(20),
    guardian        VARCHAR(100),
    phone           VARCHAR(20)
);

CREATE TABLE doctor (
    doc_id            SERIAL PRIMARY KEY,
    full_name         VARCHAR(100) NOT NULL,
    qualification     VARCHAR(100),
    exp_years         INT CHECK (exp_years >= 0),
    consultation_fee  NUMERIC(10,2) CHECK (consultation_fee >= 0),
    status            VARCHAR(20) DEFAULT 'active',
    dept_id           INT NOT NULL REFERENCES department(dept_id)
);

CREATE TABLE staff (
    staff_id       SERIAL PRIMARY KEY,
    full_name      VARCHAR(100) NOT NULL,
    role           VARCHAR(50) NOT NULL,
    shift          VARCHAR(20),
    username       VARCHAR(50) NOT NULL UNIQUE,
    password_hash  TEXT NOT NULL
);

-- Enforce that at most ONE admin can exist in the entire system
CREATE UNIQUE INDEX uq_single_admin
    ON staff ((LOWER(role)))
    WHERE LOWER(role) = 'admin';

CREATE TABLE staff_session (
    token       TEXT PRIMARY KEY,
    staff_id    INT NOT NULL REFERENCES staff(staff_id) ON DELETE CASCADE,
    created_at  TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    expires_at  TIMESTAMP NOT NULL DEFAULT (CURRENT_TIMESTAMP + INTERVAL '12 hours')
);

CREATE TABLE schedule (
    schedule_id   SERIAL PRIMARY KEY,
    doc_id        INT NOT NULL REFERENCES doctor(doc_id),
    session_date  DATE NOT NULL,
    shift         VARCHAR(20),
    start_time    TIME NOT NULL,
    end_time      TIME NOT NULL,
    max_patient   INT NOT NULL CHECK (max_patient > 0),
    CHECK (end_time > start_time)
);

CREATE TABLE appointment (
    appointment_id   SERIAL PRIMARY KEY,
    schedule_id      INT NOT NULL REFERENCES schedule(schedule_id),
    mr_no            INT NOT NULL REFERENCES patient(mr_no),
    staff_id         INT NOT NULL REFERENCES staff(staff_id),
    slot_no          INT NOT NULL CHECK (slot_no > 0),
    booking_type     VARCHAR(20),
    is_dummy_slot    BOOLEAN DEFAULT FALSE,
    status           VARCHAR(20) DEFAULT 'booked',
    override_reason  TEXT,
    created_at       TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (schedule_id, slot_no)          -- one booking per slot
);

CREATE TABLE visit (
    visit_id           SERIAL PRIMARY KEY,
    appt_id            INT NOT NULL UNIQUE REFERENCES appointment(appointment_id), -- 1 appointment -> 0..1 visit
    visit_date         DATE NOT NULL DEFAULT CURRENT_DATE,
    visit_type         VARCHAR(20),
    diagnosis          TEXT,
    prescription_text  TEXT,
    report_notes       TEXT,
    follow_up_by       DATE
);

CREATE TABLE payment (
    payment_id   SERIAL PRIMARY KEY,
    visit_id     INT NOT NULL UNIQUE REFERENCES visit(visit_id),   -- 1 visit -> 1 payment
    staff_id     INT NOT NULL REFERENCES staff(staff_id),          -- collects
    amount       NUMERIC(10,2) NOT NULL CHECK (amount >= 0),
    payer_type   VARCHAR(20),
    status       VARCHAR(20) DEFAULT 'paid',
    paid_at      TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    reversed_by  INT REFERENCES staff(staff_id),                   -- reverses (optional)
    reversed_at  TIMESTAMP
);
