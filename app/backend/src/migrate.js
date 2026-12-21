const fs = require('fs');
const path = require('path');
const { Client } = require('pg');

const dir = path.join(__dirname, '../../database/migrations');

(async () => {
  const client = new Client({
    connectionString: process.env.DATABASE_URL,
    ssl: process.env.NODE_ENV === 'production' ? { rejectUnauthorized: false } : false,
  });
  await client.connect();
  for (const file of fs.readdirSync(dir).filter(f => f.endsWith('.sql')).sort()) {
    console.log(`Running ${file}`);
    await client.query(fs.readFileSync(path.join(dir, file), 'utf8'));
  }
  await client.end();
})().catch(err => {
  console.error('Migration failed:', err.message);
  process.exit(1);
});
