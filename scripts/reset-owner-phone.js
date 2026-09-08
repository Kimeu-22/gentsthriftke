const { Pool } = require('pg');
(async () => {
  const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: process.env.PGSSL==='require'?{rejectUnauthorized:false}:undefined });
  try {
    await pool.query("UPDATE staff SET phone='254700000001' WHERE role='owner'");
    const r = await pool.query("SELECT id, phone, name, role FROM staff WHERE role='owner'");
    console.log(r.rows);
  } catch (e) { console.error(e); }
  await pool.end();
})();
