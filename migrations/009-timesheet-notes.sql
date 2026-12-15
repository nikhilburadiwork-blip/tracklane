-- TRK-47: a comment can be a note written on the timesheet for one day's work on the issue.
-- WorkDate is that day; it is NULL for ordinary comments and history entries.
ALTER TABLE dbo.Comments ADD WorkDate date NULL
GO
CREATE INDEX IX_Comments_AuthorWorkDate ON dbo.Comments (AuthorId, WorkDate) WHERE WorkDate IS NOT NULL
GO
