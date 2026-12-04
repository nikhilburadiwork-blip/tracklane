# Tracklane

A local issue tracker. It follows Linear's workflow (issues, statuses, priorities,
projects, a board view, a command palette, keyboard shortcuts) and uses a layout in
the style of the Claude Console: warm neutral colors, a left sidebar and serif page titles.
It runs entirely on your PC.

## Start it

Double-click **`start.cmd`**, or run:

```powershell
pwsh -File server.ps1
```

Your browser opens at **http://localhost:3000**. Press `Ctrl+C` in the server window to stop.
To use another port, run `pwsh -File server.ps1 -Port 4000`.

## What you need

| Requirement | Status |
|---|---|
| Windows 10/11 | ✅ |
| PowerShell 7 (`pwsh`) | ✅ already installed (`winget install Microsoft.PowerShell` if missing) |
| A modern browser (Edge/Chrome/Firefox) | ✅ |
| Node.js, Python, databases, npm packages | ❌ **not needed** |

## Features

- **Overview**: greeting, stats, your assigned issues, project progress, recent activity
- **Issues**: list view grouped by status, or a **board** with drag and drop between columns
- **Filters**: search plus status, priority, assignee, label and project
- **Issue page**: title and description that save as you type, properties panel, comments, change history
- **Projects**: status, lead, target date, color, progress bar
- **Settings**: workspace name, issue ID prefix, members, labels, theme, backup download
- **Light, dark or system theme**, and a responsive layout for phones

### Keyboard shortcuts

| Key | Action |
|---|---|
| `Ctrl+K` | Command palette (search issues, jump anywhere) |
| `C` | New issue |
| `/` | Focus search |
| `Ctrl+Enter` | Submit the new issue, comment or project form |
| `Esc` | Close the menu or dialog |

## Where data lives

Everything is stored in `data/db.json`. Delete that file to reset to the sample data in `seed.json`.
To back up, copy the file or use **Settings → Download backup**.

## Project layout

```
server.ps1        PowerShell HTTP server + JSON REST API
start.cmd         double-click launcher
seed.json         sample data used on first run
data/db.json      your data (created automatically)
public/
  index.html      app shell
  styles.css      design tokens + components (light/dark)
  app.js          the single-page app
```

## Notes

- The server only listens on `localhost`, so other devices can't reach it. Sharing it on your LAN
  needs an admin URL reservation (`netsh http add urlacl`) and a firewall rule.
- There is no login. It's built for one person or one trusted machine.
