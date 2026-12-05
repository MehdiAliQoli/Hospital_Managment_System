/* =====================================================================
   config.js  -  CONNECTING THE FRONTEND TO SUPABASE
   =====================================================================

   STEP 1: Create the database in Supabase
     1. Go to https://supabase.com, log in, open your project.
     2. Left menu -> "SQL Editor" -> "New query".
     3. Paste and RUN these files from the /database folder, IN THIS ORDER:
          01_schema.sql                 (tables)
          02_triggers_procedures.sql    (triggers, stored procedures, views)
          03_access_and_sample_data.sql (permissions + test data)
     4. Left menu -> "Table Editor": you should see 8 tables with data.

   STEP 2: Copy your project URL and anon key
     1. Left menu -> "Project Settings" (gear icon) -> "API"
        (newer dashboards: "Project Settings" -> "Data API" / "API Keys").
     2. Copy "Project URL"   -> looks like https://abcdxyz.supabase.co
     https://wvxuothghyvpfhrvmdoi.supabase.co/rest/v1/
     3. Copy the "anon public" key (a long text starting with eyJ...
        or sb_publishable_...).
        !! NEVER put the "service_role" / secret key in frontend code.

   STEP 3: Paste them below.

   STEP 4: Open index.html
     - Easiest: VS Code -> install "Live Server" extension
       -> right-click index.html -> "Open with Live Server".
     - The top bar shows "Connected" in green if everything works.

   HOW THE CONNECTION WORKS
     - index.html loads the Supabase JS library from a CDN (<script> tag).
     - Below we call supabase.createClient(URL, KEY). This gives an object `db`.
     - `db.from('table')` = normal SQL on a table (SELECT / INSERT / UPDATE / DELETE).
     - `db.rpc('sp_name', {params})` = calls our stored procedures (functions).
     - Supabase turns these calls into SQL over HTTPS (REST API called PostgREST).
   ===================================================================== */

const SUPABASE_URL = "https://wvxuothghyvpfhrvmdoi.supabase.co";   // <-- paste Project URL
const SUPABASE_ANON_KEY = "sb_publishable_IVxq7E0vGRWBx-lv1iB2BA_DTk42uac";             // <-- paste anon key

// `supabase` (lowercase) is the global object created by the CDN script.
// `db` is our connected client that the rest of the app uses.
const db = supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY);
