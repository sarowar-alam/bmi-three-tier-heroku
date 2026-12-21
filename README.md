# BMI Health Tracker - Three-Tier App on Heroku

A BMI / BMR / daily-calorie tracker with a trend chart.

| Tier | Tech | Location |
|------|------|----------|
| Presentation | React + Vite + Chart.js | `app/frontend` |
| Application | Node.js + Express | `app/backend` |
| Data | PostgreSQL | `app/database/migrations` |

On Heroku the three tiers run as **one app**:

- The Heroku build compiles the React frontend (`app/frontend/dist`).
- Express serves that static build and the `/api` routes from a single web dyno.
- Heroku Postgres is attached as an add-on and provides `DATABASE_URL`.
- Database migrations run automatically in Heroku's **release phase** on every deploy.

```mermaid
flowchart LR
  Browser --> Dyno["web dyno (Express)"]
  Dyno -->|"/"| Static["frontend/dist"]
  Dyno -->|"/api/*"| API["routes.js"]
  API --> PG[("Heroku Postgres")]
  Release["release: migrate.js"] --> PG
```

## Deployment files

| File | Purpose |
|------|---------|
| [package.json](package.json) | Root manifest required by Heroku; `heroku-postbuild` builds the frontend and installs backend deps; pins Node 22.x |
| [Procfile](Procfile) | `release` runs migrations, `web` starts the server (must use LF line endings) |
| [app/backend/src/migrate.js](app/backend/src/migrate.js) | Runs every `.sql` file in `app/database/migrations` (idempotent) |
| [app/backend/src/server.js](app/backend/src/server.js) | Serves `frontend/dist` and the API |
| [app/backend/src/db.js](app/backend/src/db.js) | Enables SSL in production (required by Heroku Postgres) |
| [deploy-heroku.ps1](deploy-heroku.ps1) | One-command provision / deploy / status / teardown |

## Prerequisites

- Windows 11 with PowerShell
- [Heroku CLI](https://devcenter.heroku.com/articles/heroku-cli) (tested with `heroku/11.15.0`)
- Git, with this repo committed on branch `main`
- A Heroku account with billing enabled (the Postgres add-on is paid, about $0.007/hour, max $5/month)

```powershell
heroku --version
git --version
```

---

## Option 1: Manual setup (step by step)

Run everything from the repo root in PowerShell. The app name used below is `bmi-three-tier`; Heroku app names are globally unique, so choose another name if it is taken.

### 1. Log in

```powershell
heroku login
heroku auth:whoami
```

### 2. Create the app

```powershell
heroku apps:create bmi-three-tier --region us
```

This prints the app URL (for example `https://bmi-three-tier-<suffix>.herokuapp.com/`) and adds a git remote named `heroku`.

### 3. Add Heroku Postgres

```powershell
heroku addons:create heroku-postgresql:essential-0 --app bmi-three-tier
heroku pg:wait --app bmi-three-tier
```

This sets the `DATABASE_URL` config var automatically.

### 4. Set config vars

```powershell
heroku config:set NODE_ENV=production --app bmi-three-tier
heroku config --app bmi-three-tier
```

`FRONTEND_URL` is not needed because the frontend and API share one origin.

### 5. Commit your code

Heroku deploys committed code only.

```powershell
git add -A
git commit -m "Deploy to Heroku"
```

### 6. Point git at Heroku

```powershell
heroku git:remote --app bmi-three-tier --remote heroku
git remote -v
```

### 7. Deploy

```powershell
git push heroku main
```

The build runs `heroku-postbuild`, then the release phase runs `node app/backend/src/migrate.js` to create the `measurements` table. The push output ends with `Released vN`.

If `git push` fails with `Authentication failed` (stale Windows Credential Manager entry), push with your Heroku token instead:

```powershell
$token = heroku auth:token
$basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("heroku:$token"))
git -c credential.helper= -c "http.extraHeader=Authorization: Basic $basic" push heroku main
```

### 8. Make sure a web dyno is running

```powershell
heroku ps:scale web=1 --app bmi-three-tier
heroku ps --app bmi-three-tier
```

### 9. Verify

```powershell
heroku open --app bmi-three-tier
curl.exe https://<your-app-url>/health      # expect {"status":"ok"}
heroku logs --tail --app bmi-three-tier
```

### Updating after code changes

```powershell
git add -A
git commit -m "Describe change"
git push heroku main
```

### Useful operations

```powershell
heroku releases --app bmi-three-tier                      # release history
heroku releases:output <version> --app bmi-three-tier     # release (migration) output
heroku run node app/backend/src/migrate.js --app bmi-three-tier   # re-run migrations
heroku pg:psql --app bmi-three-tier                       # open a SQL shell
heroku restart --app bmi-three-tier
```

### Delete everything (manual)

Destroying the app also destroys its Postgres add-on and **all data**. This cannot be undone.

```powershell
heroku apps:destroy --app bmi-three-tier --confirm bmi-three-tier
git remote remove heroku
```

Verify it is gone:

```powershell
heroku apps:info --app bmi-three-tier     # expect: Couldn't find that app.
heroku apps                               # app no longer listed
```

---

## Option 2: Automated setup with the script

[deploy-heroku.ps1](deploy-heroku.ps1) performs all the steps above. It is idempotent: re-running `Up` only creates what is missing and redeploys.

### Deploy

```powershell
.\deploy-heroku.ps1 -Action Up -Commit
```

If PowerShell blocks the script, allow it for the current session first:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

What `Up` does:

1. Checks that `heroku` and `git` are installed and the folder is a git repo.
2. Validates the deploy files and converts the Procfile to LF line endings if needed.
3. Checks the Heroku login (starts `heroku login` if needed).
4. Creates the app if it does not exist.
5. Attaches Heroku Postgres if it is not attached, then waits for it.
6. Sets `NODE_ENV=production`.
7. Commits pending changes (only with `-Commit`; otherwise it stops if the tree is dirty).
8. Sets the `heroku` git remote and pushes the current branch to `main`, authenticating with your Heroku CLI token.
9. Waits for the release (migrations) to succeed and fails if it does not.
10. Scales `web=1` and polls `/health` until it returns 200.

### Check status

```powershell
.\deploy-heroku.ps1 -Action Status
```

Shows app info, add-ons, dynos, the latest release, and a health probe.

### Delete everything

```powershell
.\deploy-heroku.ps1 -Action Down          # asks you to type the app name
.\deploy-heroku.ps1 -Action Down -Force   # no confirmation prompt
```

`Down` destroys the app and its database, removes the `heroku` git remote, and verifies the app no longer exists. Running it when the app is already gone succeeds.

### Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-Action` | `Up` | `Up`, `Down`, or `Status` |
| `-AppName` | `bmi-three-tier` | Heroku app name (lowercase letters, digits, hyphens) |
| `-Region` | `us` | Heroku region (`us` or `eu`) |
| `-PostgresPlan` | `essential-0` | Heroku Postgres plan |
| `-GitRemote` | `heroku` | Git remote name |
| `-Commit` | off | Commit all pending changes before deploying |
| `-Force` | off | Skip the confirmation prompt on `Down` |
| `-SkipHealthCheck` | off | Skip the post-deploy `/health` probe |

Example with a different name:

```powershell
.\deploy-heroku.ps1 -Action Up -AppName my-bmi-app -Commit
```

---

## Troubleshooting

| Symptom | Cause / fix |
|---------|-------------|
| `git push` says `Authentication failed` | Stale Windows Credential Manager entry. Use the token-based push in step 7, or use the script. |
| Release fails | `heroku releases:output <version> --app bmi-three-tier`. Usually a missing `DATABASE_URL` or SQL error. |
| `H10 App crashed` | `heroku logs --tail --app bmi-three-tier`. Confirm `DATABASE_URL` exists with `heroku config`. |
| `Couldn't find that app` | Wrong app name or logged in to a different account (`heroku auth:whoami`). |
| App name already taken | Heroku names are global; pass another name via `-AppName` or step 2. |
| Build warns about Node EOL | Update `engines.node` in [package.json](package.json) to a supported version. |
| Procfile process types not detected | The Procfile has CRLF line endings; the script converts it, or save it with LF. |

## Local development

Backend (needs a local PostgreSQL and a `.env` based on [app/backend/.env.example](app/backend/.env.example)):

```powershell
cd app\backend
npm install
npm run dev
```

Frontend (proxies `/api` to `http://localhost:3000`):

```powershell
cd app\frontend
npm install
npm run dev
```

Apply the schema locally:

```powershell
$env:DATABASE_URL = "postgresql://bmi_user:strongpassword@localhost:5432/bmidb"
node app\backend\src\migrate.js
```

## API

| Method | Path | Description |
|--------|------|-------------|
| `GET` | `/health` | Health check |
| `POST` | `/api/measurements` | Create a measurement (`weightKg`, `heightCm`, `age`, `sex`, `activity`, `measurementDate`) |
| `GET` | `/api/measurements` | List measurements (`limit` max 100, `offset`) |
| `GET` | `/api/measurements/trends` | Average BMI per day (`days`, default 30, max 365) |

