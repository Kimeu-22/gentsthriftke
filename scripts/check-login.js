const { Pool } = require('pg');
(async () => {
  const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: process.env.PGSSL==='require'?{rejectUnauthorized:false}:undefined });
  try {
    const r = await pool.query('SELECT id,name,role FROM staff WHERE phone=$1 AND active AND pin_hash = crypt($2, pin_hash)', ['254700000001','1234']);
    console.log(r.rows);
  } catch (e) { console.error(e); }
  await pool.end();
})();
