# Contributing

Thanks for helping. This file explains how to get started locally and how to run tests.

Local setup (Docker Postgres):

```bash
cd backend
docker compose up -d
cp .env.local.example .env
# Edit .env to set JWT_SECRET
npm install
node migrate.mjs --reset
npm run start
```

Run smoke tests (PowerShell):

```powershell
pwsh ./test-api.ps1 -Api 'http://127.0.0.1:3000'
```

Workflow:
- Create a feature branch `feature/short-description`.
- Open a PR targeting `main` with a description and tests where applicable.
- The CI will run migrations and smoke tests; do not merge until green.
