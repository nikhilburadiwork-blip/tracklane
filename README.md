# Ticker

*Small, steady progress: tasks ticking off.*

A local issue tracker. It follows Linear's workflow (issues, statuses, priorities,
projects, a board view, a command palette, keyboard shortcuts) and uses a layout in
the style of the Claude Console: warm neutral colors, a left sidebar and serif page titles.
It runs entirely on your PC and stores its data in **Microsoft SQL Server**.

> Ticker was first called **Tracklane**. The old name stays on purpose in a few technical
> places so existing data and backups keep working: the `Tracklane` database, the
> `TRACKLANE_*` environment variables, the `Tracklane Backups` folder and the
> `Tracklane nightly backup` scheduled task.

## Start it

Double-click **`start.cmd`**, or run:

```powershell
pwsh -File server.ps1
```

Your browser opens at **http://localhost:3000**. Press `Ctrl+C` in the server window to stop.

| Option | Example |
|---|---|
| Another port | `pwsh -File server.ps1 -Port 4000` |
| Another SQL Server instance | `pwsh -File server.ps1 -SqlServer ".\SQLEXPRESS"` |
| Another database name | `pwsh -File server.ps1 -Database TracklaneTest` |
| More or fewer requests at a time (default 8) | `pwsh -File server.ps1 -Threads 16` |
| SQL login instead of Windows login | set `TRACKLANE_CONNECTION_STRING` (see below) |

## What you need

| Requirement | Notes |
|---|---|
| Windows 10/11 | |
| PowerShell 7 (`pwsh`) | `winget install Microsoft.PowerShell` if missing. It includes the SQL Server driver. |
| SQL Server 2016 or newer | Any edition, including the free **Express** or **Developer** editions. The service must be running. |
| A Windows account with permission to create a database | Only needed the first time. After that, read/write on the `Tracklane` database is enough. |
| A modern browser | |

No Node.js, Python, npm packages or extra drivers are needed.

## The database

On first start the server:

1. Connects with **Windows authentication**, so no password is stored anywhere.
2. Creates the `Tracklane` database if it doesn't exist.
3. Creates or updates the tables by running any new files in `migrations/` (see [Database changes](#database-changes)).
4. Loads data: if an old `data/db.json` exists it's imported (and renamed to `db.json.migrated`), otherwise `seed.json` is loaded.

### Tables

| Table | Holds |
|---|---|
| `Meta` | workspace name, issue prefix, next issue number |
| `Members` | people, plus their sign-in: username, role (`admin`/`member`), active flag, waiting-for-approval flag, PBKDF2 password hash and salt |
| `Sessions` | signed-in browsers (SHA-256 of the session cookie, never the cookie itself; 7-day expiry) |
| `Labels` | labels |
| `Projects` | projects (`LeadId` → `Members`) |
| `Issues` | issues (`AssigneeId`/`CreatorId` → `Members`, `ProjectId` → `Projects`) |
| `IssueLabels` | many-to-many link between issues and labels |
| `Comments` | comments and change history (`IssueId` → `Issues`, cascade delete); `WorkDate` marks a note written on the timesheet for that day |
| `IssueBlocks` | which issue blocks which (TRK-45) |
| `TimeEntries` | hours per person, issue and day (people and issues with hours can't be deleted) |
| `TimeLeave` | days a person marked as leave |
| `TimeWeeks` | submitted and approved weeks (who approved, and when) |
| `SchemaVersions` | which migration files have run, with a checksum of each and when it ran |

The database enforces the rules itself:
- **Foreign keys** stop an issue pointing at a member or project that doesn't exist.
- **CHECK constraints** stop invalid statuses and priorities.
- **Unique issue numbers.**
- **Every write runs in a transaction,** so a failure never leaves half-saved data.

Several requests run at the same time (8 by default, `-Threads` to change). Each worker thread
has its own database connection, so one slow request doesn't hold up the others:
- **Row versioning** (`READ_COMMITTED_SNAPSHOT`) is switched on at start-up, so reading a list
  never waits for someone else's save. It needs no other program connected to the database at
  that moment; if one is, the server says so and tries again at the next start.
- **Saves lock the row they change** while they check for conflicts, so two people saving the
  same issue at the same moment can't both win: one saves, the other gets the "changed by
  someone else" dialog.
- **Issue numbers** are taken atomically, and **first-time setup** can only succeed once, even
  if two people try at the same moment.

The app reads through a few small endpoints instead of downloading everything:

| Endpoint | Returns |
|---|---|
| `GET /api/state` | workspace summary: settings, people, labels, projects and counts (no issues) |
| `GET /api/issues` | one page of issues. Filters: `status`, `priority`, `assignee`, `label`, `project` (comma lists; `none` = not set), `q` (search), `open=1`. Also `groupBy`, `sort=updated`, `offset`, `limit` (50 by default, 200 at most). Returns `items`, `total` and per-group `counts`. |
| `GET /api/issues/TRK-21/full` | one issue with its comments and history |
| `GET /api/overview` | the Overview numbers and lists |
| `GET /api/timesheet?week=2026-12-14` | one person's week: rows, hours, leave days and whether it's submitted or approved (`&member=` for admins) |
| `POST /api/timesheet/hours` | save one cell: `{ issueId, date, hours }` (0 removes it). Also `add` (adds to a cell, used by focus mode), `leave`, `fill` (accepted suggestions), `submit`, `withdraw`, and for admins `approve`, `reopen` |
| `GET /api/timesheet/suggest?week=2026-12-14` | suggested hours for your empty days, from your activity that week |
| `GET /api/hours?from=&to=&by=project` | the hours report, grouped by `project`, `member` or `issue` |
| `GET /api/estimates?by=project` | done issues with an estimate: estimated vs actual hours, grouped by `project` or `label`, plus the biggest overruns |
| `GET /api/workload` | admins only: everyone's hours for the last 8 weeks, long-week streaks, last leave day and any flags |
| `POST /api/dependencies` | `{ blockerId, blockedId }` (ids or keys like `TRK-12`): mark that one issue blocks another. Loops are refused. `DELETE /api/dependencies?blocker=&blocked=` removes the link |
| `GET /api/tape` | the latest 25 things that happened in the last 30 days: issues created, moved, closed or canceled, and hours logged |
| `GET /api/recap?week=2026-12-14` | one person's week: issues closed and created, comments, hours by day and issue, biggest win, streaks (`&member=` for admins) |
| `GET /api/export` | everything as one JSON file, timesheets included (Settings → Download backup) |

You can open the data in SSMS or Azure Data Studio, or query it directly:

```powershell
sqlcmd -S localhost -E -d Tracklane -Q "SELECT Number, Title, Status FROM Issues ORDER BY Number"
```

### Using a SQL login

Store the connection string in an environment variable, not in a file:

```powershell
$env:TRACKLANE_CONNECTION_STRING = "Server=localhost;Database=Tracklane;User Id=tracklane_app;Password=<your password>;TrustServerCertificate=True"
```

### Backups

- **Settings → Download backup** saves a JSON copy of everything.
- **Full database backup:** run `scripts\backup.ps1`. It writes a `.bak` file, checks it with
  `RESTORE VERIFYONLY`, keeps the newest 14 and logs each run to `backup.log`:

  ```powershell
  pwsh -File scripts\backup.ps1                                   # to C:\Users\Public\Documents\Tracklane Backups
  pwsh -File scripts\backup.ps1 -Keep 30 -CopyTo "D:\Backups\Tracklane"
  ```

  The SQL Server service account writes the file, so `-Folder` must be a folder that account can
  write to. The default folder works without changing permissions. Use `-CopyTo` to keep a second
  copy on another drive or a synced folder.
- **Nightly backups:** `pwsh -File scripts\register-backup-task.ps1` adds a Windows scheduled task
  (daily at 21:00, or `-At 23:30`). It runs as you while you're signed in, and catches up at the next
  start-up if the PC was off. Remove it with `-Remove`.
- **Restore:** stop the server, then run
  `sqlcmd -S localhost -E -Q "RESTORE DATABASE Tracklane FROM DISK='<file>.bak' WITH REPLACE"`.

To reset to sample data, run `sqlcmd -S localhost -E -Q "DROP DATABASE Tracklane"` and restart the server.

### Database changes

Every change to the tables is a numbered SQL file in `migrations/`. When the server starts it runs
the files that haven't run on this database yet, in number order, and records each one in
`SchemaVersions`. The startup banner shows the current version (`schema version 2`).

To change the database:

1. Add a new file with the next number, e.g. `migrations/003-add-issue-estimate.sql`
   (three or more digits, a dash, lowercase words).
2. Write plain T-SQL. Separate steps with a line containing only `GO` when a later step uses
   something an earlier one created (for example, add a column, `GO`, then fill it).
3. Restart the server.

What the server does for you:

- **Backs up first.** Before running new files on a database that already holds data, it makes a
  verified backup in `C:\Users\Public\Documents\Tracklane Backups\Before updates` (newest 10 kept).
  If the backup fails, nothing is changed.
- **All or nothing per file.** Each file runs in one transaction. If any step fails, the whole file
  is undone, the server prints which file failed and why, and doesn't start. Files that ran before
  it stay applied. Fix the file and restart.
- **Applied files are locked.** Each file's checksum is stored. If a file that already ran is edited,
  the server refuses to start: put the change in a new file instead. Line-ending changes (CRLF/LF)
  don't count as edits.
- **Safety checks.** It also refuses to start if the database has an update this copy of the app
  doesn't have (you're running an older version), or if a new file is numbered below one that
  already ran.
- **One at a time.** A lock stops two servers from updating the same database at once.

`001` and `002` describe the tables as they were before migrations existed. They're written to be
harmless on a database that already has those tables, so existing databases are simply recorded
as version 2. Statements SQL Server can't run inside a transaction (such as `ALTER DATABASE` or
full-text indexes) can't go in a migration; run those by hand.

## Sign-in and permissions

- **First start:** the app shows a one-time **Set up Ticker** screen. The account created there is the first **Admin**.
- **Adding people (Admin):** Settings → Members → add the person with a username, then **Set password** to
  give them a temporary password. They must choose their own password the first time they sign in.
  Members without a username can still be assigned issues; they just can't sign in.
- **Signing up:** the sign-in screen has a **Create an account** link. Anyone can ask for an account
  with a name, username and password, but they can't sign in until an Admin approves it:
  - Admins see the requests in Settings → **Waiting for approval** (the Settings link shows how many).
    Pick **Member** or **Viewer** next to the request, then **Approve** to let the person sign in.
    **Turn down** deletes the request.
  - Nobody can sign up as an Admin. An Admin can change anyone's role later in Settings → Members.
  - People who are still waiting don't appear in assignee lists or the member list.
  - To stop requests, untick **Let people request an account** in Settings → Workspace. People
    already waiting stay listed until you approve or turn them down.
  - To limit abuse, there can be at most 25 requests waiting, and one address can send at most
    10 requests an hour.
- **Roles:**

  | | Admin | Member | Viewer |
  |---|---|---|---|
  | See everything: overview, issues, board, projects, comments, people | ✔ | ✔ | ✔ |
  | Issues: create, edit, move, delete | ✔ | ✔ | |
  | Projects: create, edit | ✔ | ✔ | |
  | Projects: delete | ✔ | | |
  | Comments: add | ✔ | ✔ | ✔ |
  | Comments: delete | any | own only | own only |
  | Timesheet: log own hours and leave, add notes, submit the week | ✔ | ✔ | ✔ |
  | Timesheet: see anyone's, approve or reopen a week | ✔ | | |
  | Workload radar (who may be overworked) | ✔ | | |
  | Hours report | ✔ | ✔ | ✔ |
  | Members, roles, passwords, labels, workspace settings | ✔ | | |

  Viewers can still change their own password and theme, comment, and keep their own timesheet (TRK-47). Rules are enforced by the server on every
  request; hidden buttons are only a convenience.
- **Security:** passwords are stored as PBKDF2-SHA256 hashes (210 000 iterations, per-user salt).
  The session cookie is `HttpOnly` and `SameSite=Strict`, and changes from other websites are refused.
  5 wrong passwords lock that username for 5 minutes. Changing your password or being deactivated
  signs out your other sessions.
- **Locked out?** Anyone who can change the database on this PC can set a temporary password:

  ```powershell
  pwsh -File scripts\reset-password.ps1 -List              # see accounts
  pwsh -File scripts\reset-password.ps1 -Username alex     # asks for the temporary password
  ```

## Features

- **Overview**: stat tiles, your assigned issues, project progress, a status/priority breakdown and recent activity
- **Issues**: list view grouped by status, priority, assignee or project (or not grouped), or a **board** with drag and drop
- **Filters**: search plus status, priority, assignee, label and project
- **Issue page**: title and description that save as you type, a properties panel that stays in view, comments and change history
- **Projects**: status, lead, target date, color, progress bar
- **Finish forecast**: each active project gets a likely finish date with an earliest–latest range, from the
  issues it actually closed in the last 4 and 8 weeks (or, early on, estimated hours left at the hours being
  logged). Against the target date it's **On track**, **At risk** (likely makes it, a slower pace wouldn't) or
  **Behind**. Shown on the Projects list and project pages, and at-risk projects are flagged on the Overview.
- **Timesheet**: a week grid (Monday to Sunday) of the issues assigned to you, plus any you add.
  Type hours like `7.5` or `7:30`; each cell saves on its own. Tick **Leave** for days off. **Submit week**
  sends it to an admin, who approves it (the hours lock) or reopens it. You can withdraw a submitted week
  until it's approved. Admins see weeks waiting for approval at the top, and can open anyone's timesheet.
  **Suggest hours** fills empty past weekdays from what you did in Ticker that day (status changes,
  comments, issues you created): a normal 8-hour day is split across those issues by how much you did
  on each. Suggestions show faintly until you **Accept** them, and never overwrite hours you typed.
  The note button next to each issue adds a **note** for a day ("what I did"). It is posted as a comment
  on the issue, marked "Timesheet note for Mon 14 Dec", and listed on the timesheet. Viewers can
  log time and add notes too, so people who only need to report hours don't need Member access.
- **Hours** (P&L, hours only for now): total and approved hours for this week, last week, this month,
  last month, this year or any dates, grouped by project, person or issue, with hours per week.
  **Estimates vs actual** compares the estimate on each finished issue with the hours logged on it,
  by project or label, and lists the biggest overruns.
- **Estimates**: give an issue an estimate in hours (on the issue page or when creating it). Lists, the
  board and the timesheet show hours logged against it, in red once it goes over; project pages show
  logged hours against the total estimate.
- **Workload radar** (admins only): quietly flags anyone logging more than 45 h a week for 3 weeks
  running, or with no leave for 90 days. Flagged people show in a "Worth a check-in" card on the
  Overview; the Hours page has everyone's last 8 weeks. The limits are settings at the top of `server.ps1`.
- **Dependencies**: on an issue, add what blocks it (or what it blocks) by typing its ID. Issues with an
  open blocker are dimmed with a **Blocked** chip in lists and on the board. Closing a blocker notes it in
  the waiting issue's history and puts it in its assignee's **Unblocked for you** list on the Overview.
- **Focus mode**: on an issue, click **Focus** and everything else gets out of the way: just the issue and a
  timer. Pause, step back to Ticker (a small timer stays in the corner), or **Stop and log**, which adds the
  time, rounded to 15 minutes and editable before saving, to your timesheet for that issue and the day you
  started. The timer survives a reload.
- **Your week** (weekly recap): issues you closed, hours logged against last week, issues created, comments,
  your biggest win (the highest-priority issue you closed) and streaks: weeks of on-time timesheets (submitted
  by the following Monday) and weeks in a row closing issues. From Friday the Overview says it's ready.
  Browse back through earlier weeks; admins can look at anyone's.
- **Ticker tape**: a thin strip across the top that scrolls through what just happened (issues created,
  moved, closed or canceled, and hours logged). It updates every 30 seconds, pauses when you point at it,
  and each item opens its issue. Hide it with the × or in Settings; the choice is per person.
- **Settings**: your account and password, workspace name, issue ID prefix, members and their sign-in, labels, theme, backup download
- **Loads only what's on screen**: lists and board columns load 50 issues at a time and fetch more as you scroll; search, filters, counts and the overview are worked out by the database
- **Collapsible sidebar** (icon-only mode) with a database connection badge
- **Light, dark or system theme**, and a responsive layout for phones

### Keyboard shortcuts

| Key | Action |
|---|---|
| `Ctrl+K` | Command palette (search issues, jump anywhere) |
| `C` | New issue |
| `/` | Focus search |
| `Ctrl+Enter` | Submit the new issue, comment or project form |
| `Esc` | Close the menu or dialog |

## Known limits and how to address them

| Limit | Effect | Fix |
|---|---|---|
| **SQL Server must be running** | If the service is stopped the app shows "Database offline" and can't save. | Set the SQL Server service to start automatically. The server reconnects on the next request once it's back. |
| **PowerShell server** | Fine for a team on one PC or a small office (8 requests at a time by default), but PowerShell is slower per request than a compiled web server. | For many users, move the API to ASP.NET Core or Node.js. The app in `public/` and the database don't need to change. |
| **Search uses `LIKE`** | Searching titles and descriptions scans the issues table. Fine for tens of thousands of issues. | Add a SQL Server full-text index (by hand; it can't run inside a migration) and switch the search to `CONTAINS`. |
| **Localhost only, plain HTTP** | Other devices can't open it, and the session cookie isn't marked `Secure`. | Run behind IIS or a reverse proxy with HTTPS, then add `Secure` to the session cookie. |
| **Lockout and sign-up counters are in memory** | Restarting the server resets the wrong-password counter and the hourly sign-up limit. | Store failed attempts in the database if that matters. |
| **No automatic "undo" for a migration** | A migration that ran can't be reversed by the app. | Restore the backup taken just before it (in `Tracklane Backups\Before updates`), or write a new migration that reverses it. |
| **Backups need scheduling** | Without the scheduled task, a disk failure loses data. | Run `scripts\register-backup-task.ps1`, and use `-CopyTo` to keep copies off this PC. |

## Project layout

```
server.ps1        PowerShell HTTP server + JSON REST API (SQL Server storage)
start.cmd         double-click launcher
migrations/       numbered SQL files that create and change the tables (run once each, in order)
scripts/
  backup.ps1                 verified .bak backup with rotation
  register-backup-task.ps1   nightly backup as a Windows scheduled task
  reset-password.ps1         set a temporary password when someone is locked out
seed.json         sample data loaded into an empty database
public/
  index.html      app shell
  styles.css      design tokens + components (light/dark)
  app.js          the single-page app
```
