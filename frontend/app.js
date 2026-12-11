/* =====================================================================
   app.js  -  Hospital OPD (Doctor / Receptionist / Admin)
   `db` (Supabase client) comes from config.js.
   Every call returns { data, error }; errors from our triggers/procedures
   (e.g. "Session is full") are shown on screen.
   ===================================================================== */

// ---------------- helpers ----------------
const $ = (id) => document.getElementById(id);
const today = () => new Date().toLocaleDateString("en-CA");          // YYYY-MM-DD (local)
const esc = (v) => String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const time = (t) => (t ? t.slice(0, 5) : "");
const badge = (s) => (s ? `<span class="status ${s}">${s}</span>` : "");
let user = null;    // { user_id, full_name, role }  after login

function showMsg(text, isError = false) {
  const m = $("message");
  m.textContent = text;
  m.className = isError ? "err" : "ok";
  clearTimeout(showMsg.t);
  showMsg.t = setTimeout(() => (m.className = ""), 5000);
}

// run a Supabase call: show error or success text, return data
async function run(promise, okText) {
  const { data, error } = await promise;
  if (error) { showMsg("Error: " + error.message, true); return null; }
  if (okText) showMsg(okText);
  return data ?? true;
}

// columns = [[header, row => html], ...]
function drawTable(id, rows, columns) {
  let html = "<tr>" + columns.map((c) => `<th>${c[0]}</th>`).join("") + "</tr>";
  if (!rows || rows.length === 0) html += `<tr><td colspan="${columns.length}">No records</td></tr>`;
  else rows.forEach((r) => (html += "<tr>" + columns.map((c) => `<td>${c[1](r) ?? ""}</td>`).join("") + "</tr>"));
  $(id).innerHTML = html;
}

function fillSelect(id, rows, valFn, textFn, placeholder) {
  $(id).innerHTML = (placeholder ? `<option value="">${placeholder}</option>` : "") +
    rows.map((r) => `<option value="${valFn(r)}">${esc(textFn(r))}</option>`).join("");
}


/* =====================================================================
   LOGIN / LOGOUT
   sp_login checks the username + hashed password in the database and
   returns the user's id, name and role (admin / receptionist / doctor).
   ===================================================================== */
$("loginForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  $("loginError").textContent = "";
  const btn = $("loginBtn");
  btn.disabled = true;
  btn.textContent = "Signing in...";
  try {
    // SELECT * FROM sp_login(username, password)
    const { data, error } = await db.rpc("sp_login", { p_username: $("l_user").value.trim(), p_password: $("l_pass").value });
    if (error) {
      $("loginError").textContent = error.message.includes("Wrong") ? error.message : "Could not reach database: " + error.message;
      return;
    }
    user = data[0];
    sessionStorage.setItem("opdUser", JSON.stringify(user));   // stay logged in on refresh
    $("loginForm").reset();
    startApp();

  } finally {
    btn.disabled = false;
    btn.textContent = "Login";
  }
});

$("logoutBtn").addEventListener("click", () => {
  sessionStorage.removeItem("opdUser");
  history.replaceState(null, "", location.pathname + location.search);
  location.reload();
});

function setMobileNav(open) {
  $("sidebar").classList.toggle("open", open);
  $("navBackdrop").classList.toggle("hidden", !open);
}

$("menuToggle").addEventListener("click", () => setMobileNav(true));
$("navClose").addEventListener("click", () => setMobileNav(false));
$("navBackdrop").addEventListener("click", () => setMobileNav(false));

function startApp() {
  $("loginScreen").classList.add("hidden");
  $("appScreen").classList.remove("hidden");
  $("whoAmI").textContent = `${user.full_name} (${user.role})`;

  // show only the tabs for this role
  const tabs = [...document.querySelectorAll("#nav button")];
  tabs.forEach((b) => b.classList.toggle("hidden", !b.dataset.roles.split(" ").includes(user.role)));

  const requested = location.hash.replace("#", "");
  const allowed = tabs.filter((b) => !b.classList.contains("hidden"));
  const initial = allowed.find((b) => b.dataset.page === requested) || allowed[0];
  if (initial) openPage(initial.dataset.page, false);
  updateHoldCount();
}

function openPage(page, pushHash = true) {
  const activeBtn = document.querySelector(`#nav button[data-page="${page}"]`);
  if (!activeBtn || activeBtn.classList.contains("hidden")) return;

  document.querySelectorAll("#nav button").forEach((b) => b.classList.toggle("active", b.dataset.page === page));
  document.querySelectorAll(".page").forEach((p) => p.classList.toggle("active", p.id === page));
  $("pageTitle").textContent = activeBtn.firstChild.textContent.trim();
  setMobileNav(false);
  window.scrollTo(0, 0);

  if (pushHash && location.hash !== "#" + page) {
    history.pushState(null, "", "#" + page);
  }
  loaders[page]();
}
document.querySelectorAll("#nav button").forEach((b) => b.addEventListener("click", () => openPage(b.dataset.page)));
window.addEventListener("hashchange", () => {
  if (!user) return;
  const page = location.hash.replace("#", "");
  if (page) openPage(page, false);
});


/* =====================================================================
   ADMIN: DASHBOARD
   ===================================================================== */
async function loadDashboard() {
  const p = await db.from("patient").select("*", { count: "exact", head: true });   // SELECT COUNT(*) FROM patient
  $("statPatients").textContent = p.count ?? 0;

  const appts = (await run(db.from("v_appointment_details").select("status, is_dummy_slot").eq("session_date", today()))) || [];
  $("statToday").textContent = appts.filter((a) => a.status !== "cancelled").length;
  $("statUnpaid").textContent = appts.filter((a) => a.status === "booked" && !a.is_dummy_slot).length;

  const pays = (await run(db.from("payment").select("amount").eq("status", "paid").gte("paid_at", today()))) || [];
  $("statRevenue").textContent = pays.reduce((s, x) => s + Number(x.amount), 0);

  const sessions = await run(db.from("v_schedule_availability").select("*").eq("session_date", today()).order("start_time"));
  drawTable("tblTodaySessions", sessions, [
    ["Doctor", (r) => esc(r.doctor_name)], ["Department", (r) => esc(r.dept_name)],
    ["Time", (r) => `${time(r.start_time)} - ${time(r.end_time)}`],
    ["Booked", (r) => `${r.booked} / ${r.max_patient}`], ["Slots left", (r) => r.slots_left],
  ]);
}


/* =====================================================================
   DOCTOR: MY APPOINTMENTS  ->  open a paid appointment  ->  add visit
   ===================================================================== */
let doctorAllDates = false;

async function loadMyAppts() {
  if (!$("da_date").value) $("da_date").value = today();
  // SELECT * FROM v_appointment_details WHERE doc_id = me [AND session_date = date] AND status <> 'cancelled'
  let q = db.from("v_appointment_details").select("*").eq("doc_id", user.user_id).neq("status", "cancelled")
    .order("session_date", { ascending: false }).order("slot_no");
  if (!doctorAllDates) q = q.eq("session_date", $("da_date").value);
  const rows = await run(q);
  drawTable("tblMyAppts", rows, [
    ["Date", (r) => r.session_date], ["Slot", (r) => r.slot_no + (r.is_dummy_slot ? " (extra)" : "")],
    ["MR No", (r) => r.is_dummy_slot ? "" : r.mr_no],
    ["Patient", (r) => r.is_dummy_slot ? badge("dummy") + " <small>reserved for emergency</small>"
                                       : esc(r.patient_name) + (r.is_followup ? " " + badge("followup") : "")],
    ["Age", (r) => r.is_dummy_slot ? "" : r.age],
    ["Status", (r) => badge(r.status) + (r.status === "booked" && !r.is_dummy_slot ? " <small>(waiting for payment)</small>" : "")],
    ["", (r) => r.status === "confirmed"
        ? (r.session_date > today()
            ? `<small class="hint">Future (${r.session_date})</small>`
            : `<button class="small" onclick="openVisit(${r.appointment_id}, ${r.mr_no}, '${esc(r.patient_name)}', ${r.is_followup}, '${r.session_date}')">Open &amp; Add Visit</button>`)
        : r.status === "completed" ? `<button class="small secondary" onclick="viewVisitByAppt(${r.appointment_id})">View Visit</button>` : ""],
  ]);
}
$("da_date").addEventListener("change", () => { doctorAllDates = false; loadMyAppts(); });
$("da_all").addEventListener("click", () => { doctorAllDates = true; loadMyAppts(); });

async function openVisit(apptId, mrNo, name, isFollowup = false, sessionDate = today()) {
  if (sessionDate > today()) {
    showMsg("Cannot record a visit for a future appointment (" + sessionDate + ").", true);
    return;
  }
  $("visitPanel").classList.remove("hidden");
  $("v_type").value = isFollowup ? "follow-up" : "new";     // follow-up appointment -> follow-up visit
  $("vp_title").textContent = `Visit for ${name} (MR ${mrNo}) - Appointment #${apptId}`;
  $("v_appt").value = apptId;
  // patient's previous visits (any doctor) so the doctor sees history
  const hist = (await run(db.from("v_visit_details").select("*").eq("mr_no", mrNo).order("visit_date", { ascending: false }))) || [];
  $("vp_history").innerHTML = "<b>Previous visits</b> <small>(click to see details)</small>:" + (hist.length ? hist.map((h) =>
    `<div class="history" onclick="viewVisit(${h.visit_id})">${h.visit_date} - ${esc(h.doctor_name)}: <b>${esc(h.diagnosis)}</b></div>`).join("") : " none");
  $("visitPanel").scrollIntoView({ behavior: "smooth" });
}
$("vp_close").addEventListener("click", () => $("visitPanel").classList.add("hidden"));

$("visitForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  // SELECT sp_record_visit(doc_id, appt_id, ...)  -> checks appointment is mine & paid, then completes it
  const id = await run(db.rpc("sp_record_visit", {
    p_doc_id: user.user_id, p_appt_id: parseInt($("v_appt").value), p_visit_type: $("v_type").value,
    p_diagnosis: $("v_diag").value, p_prescription: $("v_presc").value || null,
    p_notes: $("v_notes").value || null, p_follow_up: $("v_follow").value || null,
  }));
  if (id) {
    showMsg("Visit saved (ID " + id + "). Appointment marked completed.");
    $("visitForm").reset(); $("visitPanel").classList.add("hidden"); loadMyAppts();
  }
});


/* =====================================================================
   PATIENTS (receptionist + admin): register, search, edit, delete
   ===================================================================== */
async function loadPatients() {
  const term = $("p_search").value.trim();
  let q = db.from("patient").select("*").order("mr_no", { ascending: false });
  if (term) q = /^\d+$/.test(term)
    ? q.eq("mr_no", term)                                               // WHERE mr_no = term
    : q.or(`full_name.ilike.%${term}%,phone.ilike.%${term}%`);           // WHERE name/phone ILIKE
  const rows = await run(q);

  // valid, unused follow-ups for the patients on screen:  SELECT * FROM v_followup_due WHERE mr_no IN (...)
  const ids = (rows || []).map((r) => r.mr_no);
  const due = ids.length ? (await run(db.from("v_followup_due").select("*").in("mr_no", ids))) || [] : [];

  drawTable("tblPatients", rows, [
    ["MR No", (r) => r.mr_no], ["Name", (r) => esc(r.full_name) + (r.is_dummy ? " " + badge("dummy") : "")], ["Age", (r) => r.age],
    ["Marital", (r) => r.marital_status], ["Guardian", (r) => esc(r.guardian)], ["Phone", (r) => esc(r.phone)],
    ["Follow-up", (r) => due.filter((f) => f.mr_no === r.mr_no).map((f) =>
        `<div class="followup-chip">${badge("followup")} ${esc(f.doctor_name)} – till <b>${f.follow_up_by}</b>
         <button class="small" onclick="bookFollowup(${r.mr_no}, '${esc(f.doctor_name)}')">Book free</button></div>`).join("")],
    ["", (r) => `<button class="small" onclick='editPatient(${JSON.stringify(r).replace(/'/g, "&#39;")})'>Edit</button>` +
        (user.role === "admin" && r.is_dummy
          ? `<button class="small danger" onclick="deletePatient(${r.mr_no})">Delete</button>`
          : "")],
  ]);
}

$("patientForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  const row = {
    full_name: $("p_name").value, age: $("p_age").value || null, marital_status: $("p_marital").value || null,
    guardian: $("p_guardian").value || null, phone: $("p_phone").value || null,
    is_dummy: $("p_dummy").checked,
  };
  const id = $("p_mr_no").value;
  const res = id
    ? await run(db.from("patient").update(row).eq("mr_no", id), "Patient updated")               // UPDATE
    : await run(db.from("patient").insert(row).select("mr_no").single());                         // INSERT ... RETURNING mr_no
  if (res) {
    if (!id) showMsg("Patient registered. MR No: " + res.mr_no);
    resetPatientForm(); loadPatients();
  }
});

function editPatient(r) {
  $("p_mr_no").value = r.mr_no; $("p_name").value = r.full_name; $("p_age").value = r.age ?? "";
  $("p_marital").value = r.marital_status ?? ""; $("p_guardian").value = r.guardian ?? ""; $("p_phone").value = r.phone ?? "";
  $("p_dummy").checked = r.is_dummy;
  $("p_submit").textContent = "Update Patient"; $("p_cancel").classList.remove("hidden");
}
function resetPatientForm() {
  $("patientForm").reset(); $("p_mr_no").value = "";
  $("p_submit").textContent = "Register Patient"; $("p_cancel").classList.add("hidden");
}
$("p_cancel").addEventListener("click", resetPatientForm);
$("p_search").addEventListener("input", loadPatients);

async function deletePatient(id) {
  if (!confirm("Permanently delete dummy patient " + id + " and its dummy reservations? Patients with payment or visit history cannot be deleted.")) return;
  const deleted = await run(db.from("patient").delete().eq("mr_no", id).eq("is_dummy", true).select("mr_no"));
  if (deleted === null) return;
  if (!deleted.length) {
    showMsg("Dummy patient was not found or is no longer marked as dummy.", true);
    return;
  }
  showMsg("Dummy patient deleted");
  loadPatients();
}

/* =====================================================================
   BOOK APPOINTMENT (receptionist + admin)
   ===================================================================== */
/* Searchable dropdown: the text box filters the options of the <select>.
   The full list is kept in `items`; on every key press only matching ones are shown. */
function makeSearchable(inputId, selectId, items, valFn, textFn, placeholder) {
  const draw = () => {
    const term = $(inputId).value.trim().toLowerCase();
    const shown = items.filter((x) => textFn(x).toLowerCase().includes(term));
    fillSelect(selectId, shown, valFn, textFn, `${placeholder} (${shown.length} found)`);
    if (term && shown.length === 1) $(selectId).value = valFn(shown[0]);   // auto-pick single match
  };
  $(inputId).value = "";
  $(inputId).oninput = draw;
  draw();
}

const patientText = (p) => `${p.is_dummy ? "[DUMMY] " : ""}${p.full_name} (MR ${p.mr_no}${p.phone ? ", " + p.phone : ""})`;

let bookFollowups = [];   // valid follow-ups of the selected patient
let bookSessions = [];    // upcoming sessions of the selected doctor
let bookDoctors = [];     // all active doctors (for the department / doctor pickers)
let bookDays = 14;        // how many days ahead to show ("Show more dates" adds 14)

const DAY = ["", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
const niceDate = (d) => new Date(d + "T00:00").toLocaleDateString("en-GB", { weekday: "short", day: "numeric", month: "short" });
const addDays = (d, n) => { const x = new Date(d + "T00:00"); x.setDate(x.getDate() + n); return x.toLocaleDateString("en-CA"); };

// is this session a free follow-up for the selected patient? (same rule as fn_find_followup in the DB)
const isFreeSession = (s) => bookFollowups.some((f) =>
  f.doc_id === s.doc_id && s.session_date > f.visit_date && s.session_date <= f.follow_up_by);

/* ---------- DATE CARDS (used by Book Appointment AND Reschedule) ----------
   sessions : rows from v_schedule_availability
   opts.selected, opts.onPick(id), opts.free(s) -> true for ⭐ FREE
   Cancelled = not clickable. Full = clickable but marked (needs override reason / not allowed to move). */
function renderSessionCards(containerId, sessions, opts = {}) {
  const box = $(containerId);
  if (!sessions.length) { box.innerHTML = `<p class="hint">No sessions in this period.</p>`; return; }
  box.innerHTML = sessions.map((s) => {
    const cancelled = s.status === "cancelled";
    const full = !cancelled && s.slots_left <= 0;
    const free = !cancelled && opts.free && opts.free(s);
    const cls = ["session-card", cancelled ? "cancelled" : "", full ? "full" : "", free ? "free" : "",
                 String(opts.selected) === String(s.schedule_id) ? "selected" : ""].join(" ");
    const state = cancelled ? `Cancelled – ${esc(s.cancel_reason || "")}`
                : full ? (opts.fullText || "Full – override reason needed") : `${s.slots_left} of ${s.max_patient} slots left`;
    return `<button type="button" class="${cls}" ${cancelled || (full && opts.blockFull) ? "disabled" : ""} data-id="${s.schedule_id}">
              ${free ? `<span class="star">⭐ FREE FOLLOW-UP</span>` : ""}
              <b>${niceDate(s.session_date)}</b>
              <span>${time(s.start_time)} – ${time(s.end_time)} · ${s.shift}</span>
              <small>${state}</small>
            </button>`;
  }).join("");
  box.querySelectorAll(".session-card:not([disabled])").forEach((b) => b.addEventListener("click", () => {
    box.querySelectorAll(".session-card").forEach((x) => x.classList.remove("selected"));
    b.classList.add("selected");
    opts.onPick && opts.onPick(b.dataset.id);
  }));
}

// "Dr. Ayesha: Mon · Wed · Fri (morning)" from the doctor's upcoming active sessions
function weeklyPattern(sessions) {
  const by = {};
  sessions.filter((s) => s.status === "active").forEach((s) => { (by[s.shift] = by[s.shift] || new Set()).add(s.weekday); });
  return Object.entries(by).map(([shift, days]) => [...days].sort().map((d) => DAY[d]).join(" · ") + ` (${shift})`).join(" &nbsp;|&nbsp; ");
}

// From the Patients list: open Book Appointment with the patient + follow-up doctor selected
async function bookFollowup(mrNo, doctorName) {
  openPage("book");
  await loadBook();
  $("b_patient").value = mrNo;
  await showFollowupInfo();
  const f = bookFollowups.find((x) => x.doctor_name === doctorName) || bookFollowups[0];
  if (f) await selectDoctor(f.doc_id);
}

// Green follow-up box for the selected patient; redraw cards so FREE dates get the ⭐
async function showFollowupInfo() {
  const mr = parseInt($("b_patient").value);
  bookFollowups = mr ? (await run(db.from("v_followup_due").select("*").eq("mr_no", mr))) || [] : [];
  const box = $("b_followup");
  box.classList.toggle("hidden", bookFollowups.length === 0);
  box.innerHTML = bookFollowups.map((f) =>
    `✅ <b>Free follow-up</b> with <b>${esc(f.doctor_name)}</b> (${esc(f.dept_name)}) – valid till <b>${f.follow_up_by}</b>
     <small>(from visit on ${f.visit_date}: ${esc(f.diagnosis)})</small>
     <button type="button" class="small" onclick="selectDoctor(${f.doc_id})">Show dates</button>`).join("<br>");
  drawBookCards();
}

// department -> doctor pickers (with search)
function drawDoctorPicker() {
  const dept = $("b_dept").value, term = $("b_doc_search").value.trim().toLowerCase();
  const list = bookDoctors.filter((d) => (!dept || String(d.dept_id) === dept) && d.full_name.toLowerCase().includes(term));
  fillSelect("b_doctor", list, (d) => d.doc_id, (d) => `${d.full_name} – ${d.dept_name} (Rs ${d.consultation_fee})`, `Select doctor (${list.length})`);
}

async function selectDoctor(docId) {
  const d = bookDoctors.find((x) => x.doc_id === Number(docId));
  if (d) { $("b_dept").value = d.dept_id; $("b_doc_search").value = ""; drawDoctorPicker(); $("b_doctor").value = d.doc_id; }
  bookDays = 14;
  await loadDoctorSessions();
}

// SELECT * FROM v_schedule_availability WHERE doc_id = ? AND session_date >= today ORDER BY date
async function loadDoctorSessions() {
  const doc = parseInt($("b_doctor").value);
  $("b_schedule").value = "";
  if (!doc) { bookSessions = []; $("b_pattern").classList.add("hidden"); $("b_cards").innerHTML = `<p class="hint">Select a doctor to see available dates.</p>`; $("b_more").classList.add("hidden"); return; }
  bookSessions = (await run(db.from("v_schedule_availability").select("*").eq("doc_id", doc)
    .gte("session_date", today()).order("session_date").order("start_time"))) || [];
  const pat = weeklyPattern(bookSessions);
  $("b_pattern").innerHTML = pat ? `🗓️ Available: <b>${pat}</b>` : "No upcoming sessions for this doctor. Ask admin to generate a schedule.";
  $("b_pattern").classList.remove("hidden");
  drawBookCards(true);
}

// shows the next `bookDays` days; pre-selects the nearest session with space (or the first FREE one)
function drawBookCards(autoPick = false) {
  if (!$("b_doctor").value) return;
  const until = addDays(today(), bookDays);
  const shown = bookSessions.filter((s) => s.session_date <= until);
  $("b_range_note").textContent = `(next ${bookDays} days)`;
  $("b_more").classList.toggle("hidden", !bookSessions.some((s) => s.session_date > until));
  if (autoPick || !$("b_schedule").value) {
    const open = shown.filter((s) => s.status === "active" && s.slots_left > 0);
    const pick = open.find(isFreeSession) || open[0];
    $("b_schedule").value = pick ? pick.schedule_id : "";
  }
  renderSessionCards("b_cards", shown, {
    selected: $("b_schedule").value, free: isFreeSession,
    onPick: (id) => { $("b_schedule").value = id; },
  });
}

async function loadBook() {
  bookFollowups = []; bookSessions = []; bookDays = 14;
  $("b_followup").classList.add("hidden");
  const patients = (await run(db.from("patient").select("mr_no, full_name, phone, is_dummy")
    .order("is_dummy", { ascending: false }).order("full_name"))) || [];
  makeSearchable("b_patient_search", "b_patient", patients, (p) => p.mr_no, patientText, "Select patient");

  bookDoctors = (await run(db.from("v_doctors").select("*").eq("status", "active").order("full_name"))) || [];
  const depts = [...new Map(bookDoctors.map((d) => [d.dept_id, d.dept_name])).entries()];
  $("b_dept").innerHTML = `<option value="">All departments</option>` + depts.map(([id, n]) => `<option value="${id}">${esc(n)}</option>`).join("");
  $("b_doc_search").value = "";
  drawDoctorPicker();
  loadDoctorSessions();
}

$("b_patient").addEventListener("change", showFollowupInfo);
$("b_dept").addEventListener("change", () => { drawDoctorPicker(); loadDoctorSessions(); });
$("b_doc_search").addEventListener("input", () => {
  drawDoctorPicker();
  if ($("b_doctor").options.length === 2) { $("b_doctor").selectedIndex = 1; loadDoctorSessions(); }   // single match -> pick it
});
$("b_doctor").addEventListener("change", () => { bookDays = 14; loadDoctorSessions(); });
$("b_more").addEventListener("click", () => { bookDays += 14; drawBookCards(); });

$("bookForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  if (!$("b_patient").value) return showMsg("Select a patient", true);
  if (!$("b_schedule").value) return showMsg("Select a session (date card)", true);
  // SELECT sp_book_appointment(schedule_id, mr_no, staff_id, type, override_reason)
  const id = await run(db.rpc("sp_book_appointment", {
    p_schedule_id: parseInt($("b_schedule").value), p_mr_no: parseInt($("b_patient").value),
    p_staff_id: user.user_id, p_booking_type: $("b_type").value, p_override_reason: $("b_override").value || null,
  }));
  if (id) {
    const isDummy = $("b_patient").selectedOptions[0].text.startsWith("[DUMMY]");
    // the database decides if it is a free follow-up (trigger T2)
    const a = await run(db.from("v_appointment_details").select("is_followup").eq("appointment_id", id).single());
    showMsg(isDummy ? "Emergency slot #" + id + " reserved (DUMMY)."
      : a && a.is_followup ? "FREE follow-up #" + id + " booked (Rs 0). Confirm in Appointments & Payment."
      : "Appointment #" + id + " booked. Confirm payment in Appointments & Payment.");
    $("b_override").value = "";
    await showFollowupInfo();
    await loadDoctorSessions();            // refresh slots left, keep the same doctor
  }
});


/* =====================================================================
   APPOINTMENTS & PAYMENT (receptionist + admin)
   Receipt -> patient pays -> Confirm Payment.  Cancel (refunds if paid).
   ===================================================================== */
async function loadAppointments() {
  if (!$("a_date").value) $("a_date").value = today();
  let q = db.from("v_appointment_details").select("*").eq("session_date", $("a_date").value)
    .order("doctor_name").order("slot_no");
  if ($("a_filter").value) q = q.eq("status", $("a_filter").value);
  const rows = await run(q);
  drawTable("tblAppointments", rows, [
    ["#", (r) => r.appointment_id],
    ["Patient", (r) => r.is_dummy_slot ? badge("dummy") + " <small>reserved for emergency</small>"
                                       : `${esc(r.patient_name)} <small>(MR ${r.mr_no})</small>` + movedNote(r)],
    ["Doctor", (r) => esc(r.doctor_name)], ["Time", (r) => `${time(r.start_time)}-${time(r.end_time)}`],
    ["Slot", (r) => r.slot_no + (r.is_extra ? " " + badge("extra") : "") + (r.booking_type === "emergency" ? " <small>(emergency)</small>" : "")],
    ["Fee", (r) => r.is_followup ? "Rs 0 " + badge("followup") : "Rs " + r.consultation_fee],
    ["Status", (r) => badge(r.status)], ["Payment", (r) => badge(r.payment_status) || "unpaid"],
    ["Actions", (r) => {
      if (r.is_dummy_slot && r.status === "booked")
        return `<button class="small" onclick="openAssign(${r.appointment_id})">Assign Patient</button>` +
               `<button class="small danger" onclick="cancelAppt(${r.appointment_id}, 'booked')">Release</button>`;
      let b = `<button class="small secondary" onclick="printReceipt(${r.appointment_id})">Receipt</button>`;
      if (r.status === "booked") b += `<button class="small" onclick="confirmPayment(${r.appointment_id})">Confirm Payment</button>`;
      if (r.status === "booked" || r.status === "confirmed")
        b += `<button class="small" onclick="openReschedule(${r.appointment_id})">Reschedule</button>` +
             `<button class="small danger" onclick="cancelAppt(${r.appointment_id}, '${r.status}')">Cancel</button>`;
      return b;
    }],
  ]);
}

// "moved from Mon 7 Dec – Doctor emergency"
const movedNote = (r) => r.rescheduled_from
  ? `<br><small class="moved">↪ moved from ${niceDate(r.original_date)} – ${esc(r.reschedule_reason || "")}</small>` : "";

["a_date", "a_filter"].forEach((id) => $(id).addEventListener("change", loadAppointments));

async function confirmPayment(apptId) {
  if (!confirm("Has the patient paid the receipt for appointment #" + apptId + "?")) return;
  // SELECT sp_confirm_payment(appt_id, staff_id, payer_type) -> amount = doctor's fee; appointment -> confirmed
  if (await run(db.rpc("sp_confirm_payment", { p_appt_id: apptId, p_staff_id: user.user_id, p_payer_type: $("a_payer").value }),
    "Payment confirmed. Patient can now see the doctor.")) loadAppointments();
}

async function cancelAppt(apptId, status) {
  const note = status === "confirmed" || status === "on_hold" ? " If paid, the payment will be reversed (refund)." : "";
  if (!confirm("Cancel appointment #" + apptId + "?" + note)) return;
  // SELECT sp_cancel_appointment(appt_id, staff_id)
  if (await run(db.rpc("sp_cancel_appointment", { p_appt_id: apptId, p_staff_id: user.user_id }), "Appointment cancelled")) refreshCurrent();
}

// reload whichever page is open (appointments or reschedule list)
function refreshCurrent() {
  const page = document.querySelector(".page.active")?.id;
  if (page && loaders[page]) loaders[page]();
  updateHoldCount();
}

/* ---------- RESCHEDULE POPUP: move one patient to another date of the SAME doctor ---------- */
async function openReschedule(apptId) {
  const a = await run(db.from("v_appointment_details").select("*").eq("appointment_id", apptId).single());
  if (!a) return;
  const sessions = ((await run(db.from("v_schedule_availability").select("*").eq("doc_id", a.doc_id)
    .gte("session_date", today()).eq("status", "active").order("session_date").order("start_time"))) || [])
    .filter((s) => s.schedule_id !== a.schedule_id);
  let picked = null;
  openModal(`<h3>Reschedule – ${esc(a.patient_name)} (MR ${a.mr_no})</h3>
    <p class="hint">Current: <b>${niceDate(a.session_date)} ${time(a.start_time)}</b> with ${esc(a.doctor_name)}.
      ${a.payment_status === "paid" ? "Payment is kept (no new charge)." : ""} ${a.is_followup ? "Free follow-up is kept." : ""}</p>
    <div id="rs_cards" class="cards-grid"></div>
    <button type="button" id="rs_save">Move to selected date</button>`);
  renderSessionCards("rs_cards", sessions, { blockFull: true, fullText: "Full", onPick: (id) => (picked = id) });
  $("rs_save").onclick = async () => {
    if (!picked) return showMsg("Choose a date first", true);
    // SELECT sp_reschedule_appointment(staff_id, appt_id, new_schedule_id)
    if (await run(db.rpc("sp_reschedule_appointment", { p_staff_id: user.user_id, p_appt_id: apptId, p_new_schedule: parseInt(picked) }),
      "Appointment moved. Inform the patient.")) { closeModal(); refreshCurrent(); }
  };
}


/* =====================================================================
   RESCHEDULE & CALL LIST (receptionist + admin)
   ===================================================================== */
async function loadReschedule() {
  // patients from cancelled sessions that could not be placed automatically
  const hold = await run(db.from("v_appointment_details").select("*").eq("status", "on_hold").order("session_date"));
  drawTable("tblOnHold", hold, [
    ["Patient", (r) => `${esc(r.patient_name)} <small>(MR ${r.mr_no})</small>`], ["Phone", (r) => esc(r.phone) || "-"],
    ["Doctor", (r) => esc(r.doctor_name)], ["Cancelled date", (r) => niceDate(r.session_date)],
    ["Payment", (r) => (r.is_followup ? badge("followup") + " " : "") + (badge(r.payment_status) || "unpaid")],
    ["", (r) => `<button class="small" onclick="openReschedule(${r.appointment_id})">Reschedule</button>` +
               `<button class="small danger" onclick="cancelAppt(${r.appointment_id}, 'on_hold')">Cancel / Refund</button>`],
  ]);

  // patients that were moved and whose new date is still ahead -> call them
  const moved = await run(db.from("v_appointment_details").select("*").not("rescheduled_from", "is", null)
    .in("status", ["booked", "confirmed"]).gte("session_date", today()).order("session_date"));
  drawTable("tblMoved", moved, [
    ["Patient", (r) => `${esc(r.patient_name)} <small>(MR ${r.mr_no})</small>`], ["Phone", (r) => esc(r.phone) || "-"],
    ["Doctor", (r) => esc(r.doctor_name)],
    ["Old date", (r) => `<s>${niceDate(r.original_date)}</s> <small>${esc(r.reschedule_reason || "")}</small>`],
    ["New date", (r) => `<b>${niceDate(r.session_date)}</b> ${time(r.start_time)} · slot ${r.slot_no}`],
    ["Payment", (r) => (r.is_followup ? badge("followup") + " " : "") + (badge(r.payment_status) || "unpaid")],
    ["", (r) => `<button class="small" onclick="openReschedule(${r.appointment_id})">Other date</button>` +
               `<button class="small danger" onclick="cancelAppt(${r.appointment_id}, '${r.status}')">Cancel / Refund</button>`],
  ]);
}

// red number on the "Reschedule" menu item = patients waiting for a new date
async function updateHoldCount() {
  if (!user || user.role === "doctor") return;
  const { count } = await db.from("appointment").select("*", { count: "exact", head: true }).eq("status", "on_hold");
  $("holdCount").textContent = count || "";
  $("holdCount").classList.toggle("hidden", !count);
}

// Popup to put a real emergency patient into a DUMMY slot
async function openAssign(apptId) {
  const patients = (await run(db.from("patient").select("mr_no, full_name, phone, is_dummy")
    .eq("is_dummy", false).order("full_name"))) || [];
  openModal(`<h3>Assign patient to DUMMY slot #${apptId}</h3>
    <form id="assignForm">
      <input id="as_search" placeholder="🔍 Search patient (name, MR no, phone)">
      <select id="as_patient" required></select>
      <small>Not registered yet? Register them in the Patients tab first.</small>
      <button type="submit">Assign to this slot</button>
    </form>`);
  makeSearchable("as_search", "as_patient", patients, (p) => p.mr_no, patientText, "Select patient");
  $("assignForm").onsubmit = async (e) => {
    e.preventDefault();
    // SELECT sp_assign_dummy_slot(appt_id, mr_no, staff_id)
    if (await run(db.rpc("sp_assign_dummy_slot", { p_appt_id: apptId, p_mr_no: parseInt($("as_patient").value), p_staff_id: user.user_id }),
      "Patient assigned to emergency slot. Print receipt and confirm payment.")) {
      closeModal(); loadAppointments(); printReceipt(apptId);
    }
  };
}

// Opens a small printable receipt (challan) in a new window
async function printReceipt(apptId) {
  const r = await run(db.from("v_appointment_details").select("*").eq("appointment_id", apptId).single());
  if (!r) return;
  const w = window.open("", "_blank", "width=420,height=600");
  w.document.write(`<html><head><title>Receipt #${apptId}</title>
    <style>body{font-family:Arial;padding:20px}h2{margin:0}td{padding:4px 8px}hr{border:1px dashed #999}</style></head><body>
    <h2>Hospital OPD</h2><p>Appointment Receipt</p><hr>
    <table>
      <tr><td>Receipt / Appt #</td><td><b>${apptId}</b></td></tr>
      <tr><td>MR No</td><td>${r.mr_no}</td></tr>
      <tr><td>Patient</td><td>${esc(r.patient_name)}</td></tr>
      <tr><td>Doctor</td><td>${esc(r.doctor_name)} (${esc(r.dept_name)})</td></tr>
      <tr><td>Date / Time</td><td>${r.session_date} ${time(r.start_time)}</td></tr>
      <tr><td>Slot No</td><td>${r.slot_no}</td></tr>
      <tr><td>Fee</td><td><b>Rs ${r.is_followup ? 0 : r.payment_status === "paid" ? r.amount : r.consultation_fee}</b>
          ${r.is_followup ? "<br><small>FREE FOLLOW-UP</small>" : ""}</td></tr>
      <tr><td>Payment</td><td>${r.payment_status === "paid" ? "PAID" : "UNPAID - pay at counter"}</td></tr>
      <tr><td>Issued by</td><td>${esc(user.full_name)}</td></tr>
    </table><hr><small>${new Date().toLocaleString()}</small>
    <script>window.print()<\/script></body></html>`);
  w.document.close();
}


/* =====================================================================
   VISITS (doctor: own visits, admin: all visits)
   ===================================================================== */
async function loadVisits() {
  let q = db.from("v_visit_details").select("*").order("visit_date", { ascending: false });
  if (user.role === "doctor") q = q.eq("doc_id", user.user_id);       // doctor sees only his own
  const term = $("vs_search").value.trim();
  if (term) q = q.ilike("patient_name", `%${term}%`);
  const rows = await run(q);
  const short = (t) => (t && t.length > 40 ? esc(t.slice(0, 40)) + "…" : esc(t));
  drawTable("tblVisits", rows, [
    ["Date", (r) => r.visit_date], ["Patient", (r) => `${esc(r.patient_name)} <small>(MR ${r.mr_no})</small>`],
    ["Doctor", (r) => esc(r.doctor_name)], ["Diagnosis", (r) => short(r.diagnosis)],
    ["", (r) => (r.edit_count ? badge("edited") : "")],
    ["", (r) => `<button class="small" onclick="viewVisit(${r.visit_id})">View</button>`],
  ]);
}

/* ---------- POPUP: view full visit (+ edit for own visits) ---------- */
function openModal(html) { $("modalBody").innerHTML = html; $("modal").classList.remove("hidden"); }
function closeModal() { $("modal").classList.add("hidden"); }
$("modal").addEventListener("click", (e) => { if (e.target.id === "modal") closeModal(); });   // click outside closes

async function viewVisitByAppt(apptId) {
  const v = await run(db.from("visit").select("visit_id").eq("appt_id", apptId).single());
  if (v) viewVisit(v.visit_id);
}

async function viewVisit(visitId) {
  // SELECT * FROM v_visit_details WHERE visit_id = ?
  const v = await run(db.from("v_visit_details").select("*").eq("visit_id", visitId).single());
  if (!v) return;
  const hist = v.edit_count
    ? (await run(db.from("v_visit_edit_history").select("*").eq("visit_id", visitId).order("edited_at", { ascending: false }))) || []
    : [];
  const fields = [
    ["Visit type", "old_visit_type", "new_visit_type"],
    ["Diagnosis", "old_diagnosis", "new_diagnosis"],
    ["Prescription", "old_prescription", "new_prescription"],
    ["Report notes", "old_report_notes", "new_report_notes"],
    ["Follow up by", "old_follow_up_by", "new_follow_up_by"],
  ];
  const renderHistory = (rows) => rows.map((h) => {
    const diffs = fields
      .filter(([, o, n]) => (h[o] ?? "") !== (h[n] ?? ""))
      .map(([label, o, n]) => `<div><b>${label}:</b> <span class="diff-old">${esc(h[o]) || "(empty)"}</span> → <span class="diff-new">${esc(h[n]) || "(empty)"}</span></div>`)
      .join("");
    return `<div class="edit-history-item">
      <div class="edit-history-head">✏️ <b>${esc(h.edited_by_name)}</b> · ${new Date(h.edited_at).toLocaleString()}</div>
      ${diffs || `<div class="hint">No field values changed</div>`}
    </div>`;
  }).join("");

  const canEdit = user.role === "doctor" && v.doc_id === user.user_id;
  openModal(`<h3>Visit #${v.visit_id}</h3>
    <div class="detail">
      <b>Patient</b><div>${esc(v.patient_name)} (MR ${v.mr_no}${v.age != null ? ", age " + v.age : ""})</div>
      <b>Doctor</b><div>${esc(v.doctor_name)} – ${esc(v.dept_name)}</div>
      <b>Visit date</b><div>${v.visit_date}</div>
      <b>Visit type</b><div>${v.visit_type}</div>
      <b>Diagnosis</b><div>${esc(v.diagnosis)}</div>
      <b>Prescription</b><div>${esc(v.prescription_text) || "-"}</div>
      <b>Report notes</b><div>${esc(v.report_notes) || "-"}</div>
      <b>Follow up by</b><div>${v.follow_up_by || "-"}</div>
    </div>
    ${v.edit_count ? `<div class="edit-log">
      <div>✏️ Edited <b>${v.edit_count}</b> time${v.edit_count > 1 ? "s" : ""} (last by <b>${esc(v.updated_by_name)}</b> on <b>${new Date(v.updated_at).toLocaleString()}</b>)</div>
      <div class="edit-history-list">${renderHistory(hist)}</div>
    </div>` : ""}
    ${canEdit ? `<button onclick='editVisit(${JSON.stringify(v).replace(/'/g, "&#39;")})'>Edit Visit</button>` : ""}`);
}

function editVisit(v) {
  openModal(`<h3>Edit Visit #${v.visit_id} – ${esc(v.patient_name)}</h3>
    <p class="hint">Every edit is logged with your name and the date/time.</p>
    <form id="editVisitForm">
      <select id="ev_type"><option value="new">New</option><option value="follow-up">Follow-up</option></select>
      <input id="ev_diag" placeholder="Diagnosis" required>
      <textarea id="ev_presc" placeholder="Prescription" rows="3"></textarea>
      <textarea id="ev_notes" placeholder="Report notes" rows="3"></textarea>
      <label>Follow up by <input id="ev_follow" type="date"></label>
      <button type="submit">Save Changes</button>
    </form>`);
  $("ev_type").value = v.visit_type; $("ev_diag").value = v.diagnosis;
  $("ev_presc").value = v.prescription_text ?? ""; $("ev_notes").value = v.report_notes ?? "";
  $("ev_follow").value = v.follow_up_by ?? "";
  $("editVisitForm").onsubmit = async (e) => {
    e.preventDefault();
    if (!confirm("Save changes? This edit will be logged.")) return;
    // SELECT sp_update_visit(doc_id, visit_id, ...)  -> trigger stamps updated_by / updated_at / edit_count
    const ok = await run(db.rpc("sp_update_visit", {
      p_doc_id: user.user_id, p_visit_id: v.visit_id, p_visit_type: $("ev_type").value,
      p_diagnosis: $("ev_diag").value, p_prescription: $("ev_presc").value || null,
      p_notes: $("ev_notes").value || null, p_follow_up: $("ev_follow").value || null,
    }), "Visit updated (edit logged)");
    if (ok) { viewVisit(v.visit_id); if ($("visits").classList.contains("active")) loadVisits(); }
  };
}
$("vs_search").addEventListener("input", loadVisits);


/* =====================================================================
   PAYMENTS (receptionist + admin)
   ===================================================================== */
async function loadPayments() {
  if (!$("pay_date").value) $("pay_date").value = today();
  const d = $("pay_date").value;
  // paid_at between start and end of the chosen day
  const next = new Date(d); next.setDate(next.getDate() + 1);
  const rows = await run(db.from("v_payment_details").select("*")
    .gte("paid_at", d).lt("paid_at", next.toISOString().slice(0, 10)).order("payment_id", { ascending: false }));
  drawTable("tblPayments", rows, [
    ["ID", (r) => r.payment_id], ["Appt", (r) => r.appt_id], ["Patient", (r) => esc(r.patient_name)],
    ["Doctor", (r) => esc(r.doctor_name)], ["Amount", (r) => "Rs " + r.amount], ["Payer", (r) => r.payer_type],
    ["Status", (r) => badge(r.status)], ["Confirmed by", (r) => esc(r.confirmed_by)],
    ["Time", (r) => new Date(r.paid_at).toLocaleTimeString()], ["Reversed by", (r) => esc(r.reversed_by_name)],
  ]);
}
$("pay_date").addEventListener("change", loadPayments);


/* =====================================================================
   ADMIN: SCHEDULES
   ===================================================================== */
async function loadSchedules() {
  const docs = (await run(db.from("v_doctors").select("doc_id, full_name").eq("status", "active").order("full_name"))) || [];
  fillSelect("s_doctor", docs, (d) => d.doc_id, (d) => d.full_name, "Select doctor");
  fillSelect("g_doctor", docs, (d) => d.doc_id, (d) => d.full_name, "Select doctor");
  const keep = $("sf_doctor").value;
  fillSelect("sf_doctor", docs, (d) => d.doc_id, (d) => d.full_name, "All doctors");
  $("sf_doctor").value = keep;
  if (!$("g_from").value) { $("g_from").value = today(); $("g_to").value = addDays(today(), 30); }

  // SELECT * FROM v_schedule_availability WHERE ... (filter: upcoming / past / cancelled)
  let q = db.from("v_schedule_availability").select("*");
  if ($("sf_doctor").value) q = q.eq("doc_id", $("sf_doctor").value);
  const when = $("sf_when").value;
  if (when === "upcoming") q = q.gte("session_date", today()).eq("status", "active").order("session_date").order("start_time");
  if (when === "past") q = q.lt("session_date", today()).order("session_date", { ascending: false });
  if (when === "cancelled") q = q.eq("status", "cancelled").order("session_date", { ascending: false });
  const rows = await run(q.limit(200));
  drawTable("tblSchedules", rows, [
    ["ID", (r) => r.schedule_id], ["Doctor", (r) => esc(r.doctor_name)], ["Date", (r) => niceDate(r.session_date)],
    ["Shift", (r) => r.shift], ["Time", (r) => `${time(r.start_time)} - ${time(r.end_time)}`],
    ["Booked", (r) => `${r.booked} / ${r.max_patient}` + (r.dummy_reserved ? ` <small>(${r.dummy_reserved} dummy)</small>` : "")],
    ["Status", (r) => r.status === "cancelled" ? badge("cancelled") + ` <small>${esc(r.cancel_reason || "")}</small>` : badge("active")],
    ["", (r) => r.status === "cancelled"
        ? `<button class="small secondary" onclick="openPage('reschedule')">Call list</button>`
        : r.session_date >= today()
          ? `<button class="small danger" onclick="cancelSession(${r.schedule_id}, '${esc(r.doctor_name)}', '${r.session_date}', ${r.booked})">Cancel Session</button>` +
            (r.booked === 0 && !r.extra ? `<button class="small secondary" onclick="deleteSchedule(${r.schedule_id})">Delete</button>` : "")
          : ""],
  ]);
}
["sf_doctor", "sf_when"].forEach((id) => $(id).addEventListener("change", loadSchedules));

$("schedForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  const ok = await run(db.from("schedule").insert({                       // INSERT INTO schedule
    doc_id: parseInt($("s_doctor").value), session_date: $("s_date").value, shift: $("s_shift").value,
    start_time: $("s_start").value, end_time: $("s_end").value, max_patient: parseInt($("s_max").value),
  }), "Schedule added");
  if (ok) { $("schedForm").reset(); loadSchedules(); }
});

// Generate sessions from a weekly pattern
$("genForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  const days = [...document.querySelectorAll("#g_days input:checked")].map((c) => parseInt(c.value));
  if (!days.length) return showMsg("Tick at least one day", true);
  // SELECT sp_generate_schedule(admin_id, doc_id, days[], shift, start, end, max, from, to)
  const n = await run(db.rpc("sp_generate_schedule", {
    p_admin_id: user.user_id, p_doc_id: parseInt($("g_doctor").value), p_days: days, p_shift: $("g_shift").value,
    p_start: $("g_start").value, p_end: $("g_end").value, p_max: parseInt($("g_max").value),
    p_from: $("g_from").value, p_to: $("g_to").value,
  }));
  if (n !== null) { showMsg(`${n} session(s) created. Existing ones were skipped.`); loadSchedules(); }
});

// Cancel a whole session -> database moves patients automatically
async function cancelSession(id, doctor, date, booked) {
  const reason = prompt(`Cancel ${doctor}'s session on ${niceDate(date)}?\n${booked} patient(s) will be moved automatically to the doctor's next session with space.\n\nReason (e.g. Doctor emergency):`);
  if (reason === null) return;
  // SELECT sp_cancel_session(admin_id, schedule_id, reason)  -> {"moved":..,"on_hold":..,"released_dummy":..}
  const r = await run(db.rpc("sp_cancel_session", { p_admin_id: user.user_id, p_schedule_id: id, p_reason: reason }));
  if (!r) return;
  openModal(`<h3>Session cancelled</h3>
    <div class="detail">
      <b>Moved</b><div>${r.moved} patient(s) moved to the next available session</div>
      <b>Needs reschedule</b><div>${r.on_hold} patient(s) – no free session found</div>
      <b>Dummy slots</b><div>${r.released_dummy} released</div>
    </div>
    <p class="hint">Reception should call the patients to inform them of the new date.</p>
    <button onclick="closeModal(); openPage('reschedule')">Open call list</button>`);
  loadSchedules(); updateHoldCount();
}

async function deleteSchedule(id) {
  if (!confirm("Delete schedule " + id + "? (only if it has no appointments)")) return;
  if (await run(db.from("schedule").delete().eq("schedule_id", id), "Schedule deleted")) loadSchedules();
}


/* =====================================================================
   ADMIN: DEPARTMENTS + DOCTOR ACCOUNTS
   ===================================================================== */
async function loadDoctors() {
  const depts = (await run(db.from("department").select("*").order("dept_name"))) || [];
  fillSelect("doc_dept", depts, (d) => d.dept_id, (d) => d.dept_name, "Select department");
  drawTable("tblDepartments", depts, [["ID", (r) => r.dept_id], ["Department", (r) => esc(r.dept_name)]]);

  const docs = await run(db.from("v_doctors").select("*").order("doc_id"));   // view hides password_hash
  drawTable("tblDoctors", docs, [
    ["ID", (r) => r.doc_id], ["Name", (r) => esc(r.full_name)], ["Qualification", (r) => esc(r.qualification)],
    ["Exp", (r) => r.exp_years], ["Fee", (r) => "Rs " + r.consultation_fee], ["Department", (r) => esc(r.dept_name)],
    ["Username", (r) => esc(r.username)], ["Status", (r) => badge(r.status)],
    ["", (r) => `<button class="small" onclick="setStatus('doctor', ${r.doc_id}, '${r.status}')">${r.status === "active" ? "Deactivate" : "Activate"}</button>`],
  ]);
}

$("deptForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  if (await run(db.from("department").insert({ dept_name: $("d_name").value }), "Department added")) { $("deptForm").reset(); loadDoctors(); }
});

$("docForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  // SELECT sp_create_doctor(admin_id, ...)  -> password stored as a bcrypt hash
  const id = await run(db.rpc("sp_create_doctor", {
    p_admin_id: user.user_id, p_name: $("doc_name").value, p_qual: $("doc_qual").value || null,
    p_exp: $("doc_exp").value ? parseInt($("doc_exp").value) : null, p_fee: Number($("doc_fee").value),
    p_dept_id: parseInt($("doc_dept").value), p_username: $("doc_user").value.trim(), p_password: $("doc_pass").value,
  }));
  if (id) { showMsg("Doctor account created (ID " + id + ")"); $("docForm").reset(); loadDoctors(); }
});

async function setStatus(type, id, current) {
  const newStatus = current === "active" ? "inactive" : "active";
  // SELECT sp_set_account_status(admin_id, type, id, status)
  if (await run(db.rpc("sp_set_account_status", { p_admin_id: user.user_id, p_type: type, p_id: id, p_status: newStatus }),
    "Account " + newStatus)) type === "doctor" ? loadDoctors() : loadStaff();
}


/* =====================================================================
   ADMIN: STAFF ACCOUNTS
   ===================================================================== */
async function loadStaff() {
  if (user.role !== "admin") { showMsg("Only admin can manage staff", true); return; }
  const rows = await run(db.from("v_staff").select("*").order("staff_id"));
  drawTable("tblStaff", rows, [
    ["ID", (r) => r.staff_id], ["Name", (r) => esc(r.full_name)], ["Role", (r) => r.role], ["Shift", (r) => r.shift],
    ["Username", (r) => esc(r.username)], ["Status", (r) => badge(r.status)],
    ["", (r) => r.role === "admin" || r.staff_id === user.user_id ? "(single admin)" :
        `<button class="small" onclick="setStatus('staff', ${r.staff_id}, '${r.status}')">${r.status === "active" ? "Deactivate" : "Activate"}</button>`],
  ]);
}

$("staffForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  if (user.role !== "admin") { showMsg("Only admin can create staff accounts", true); return; }
  const id = await run(db.rpc("sp_create_staff", {
    p_admin_id: user.user_id, p_name: $("st_name").value, p_role: $("st_role").value,
    p_shift: $("st_shift").value, p_username: $("st_user").value.trim(), p_password: $("st_pass").value,
  }));
  if (id) { showMsg("Staff account created (ID " + id + ")"); $("staffForm").reset(); loadStaff(); }
});


/* =====================================================================
   START
   ===================================================================== */
const loaders = {
  dashboard: loadDashboard, myAppts: loadMyAppts, patients: loadPatients, book: loadBook,
  appointments: loadAppointments, visits: loadVisits, payments: loadPayments,
  schedules: loadSchedules, doctors: loadDoctors, staff: loadStaff, reschedule: loadReschedule,
};

// already logged in (page refresh)?
const saved = sessionStorage.getItem("opdUser");
if (saved) { user = JSON.parse(saved); startApp(); }
