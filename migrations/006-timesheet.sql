-- TRK-37: timesheets. Hours per person, issue and day; leave days; weekly submit/approve.
-- People and issues with hours can't be deleted (the server explains why), so the hours report never loses history.
CREATE TABLE dbo.TimeEntries (
  MemberId  nvarchar(40)  NOT NULL CONSTRAINT FK_TimeEntries_Member REFERENCES dbo.Members(Id),
  IssueId   nvarchar(40)  NOT NULL CONSTRAINT FK_TimeEntries_Issue  REFERENCES dbo.Issues(Id),
  WorkDate  date          NOT NULL,
  Hours     decimal(4, 2) NOT NULL CONSTRAINT CK_TimeEntries_Hours CHECK (Hours > 0 AND Hours <= 24),
  UpdatedAt bigint        NOT NULL,
  CONSTRAINT PK_TimeEntries PRIMARY KEY (MemberId, WorkDate, IssueId))
GO
CREATE INDEX IX_TimeEntries_Issue ON dbo.TimeEntries (IssueId) INCLUDE (Hours)
GO
CREATE INDEX IX_TimeEntries_WorkDate ON dbo.TimeEntries (WorkDate) INCLUDE (MemberId, IssueId, Hours)
GO
CREATE TABLE dbo.TimeLeave (
  MemberId  nvarchar(40)  NOT NULL CONSTRAINT FK_TimeLeave_Member REFERENCES dbo.Members(Id) ON DELETE CASCADE,
  LeaveDate date          NOT NULL,
  CONSTRAINT PK_TimeLeave PRIMARY KEY (MemberId, LeaveDate))
GO
-- One row per person per week once it has been submitted. WeekStart is always a Monday.
CREATE TABLE dbo.TimeWeeks (
  MemberId    nvarchar(40) NOT NULL CONSTRAINT FK_TimeWeeks_Member REFERENCES dbo.Members(Id) ON DELETE CASCADE,
  WeekStart   date         NOT NULL CONSTRAINT CK_TimeWeeks_Monday CHECK (DATEDIFF(day, '19000101', WeekStart) % 7 = 0),
  Status      nvarchar(20) NOT NULL CONSTRAINT CK_TimeWeeks_Status CHECK (Status IN ('submitted', 'approved')),
  SubmittedAt bigint       NOT NULL,
  ApprovedBy  nvarchar(40) NULL CONSTRAINT FK_TimeWeeks_Approver REFERENCES dbo.Members(Id),
  ApprovedAt  bigint       NULL,
  CONSTRAINT PK_TimeWeeks PRIMARY KEY (MemberId, WeekStart))
GO
