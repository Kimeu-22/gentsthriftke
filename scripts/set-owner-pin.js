const { Pool } = require('pg');
(async () => {
  const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: process.env.PGSSL==='require'?{rejectUnauthorized:false}:undefined });
  try {
    await pool.query("UPDATE staff SET pin_hash = crypt('1234', gen_salt('bf')) WHERE role='owner'");
    const r = await pool.query("SELECT id, phone, name, role FROM staff WHERE role='owner'");
    console.log('updated owner pin, owner row:', r.rows);
  } catch (e) { console.error(e); }
  await pool.end();
})();
