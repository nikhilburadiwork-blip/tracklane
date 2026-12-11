-- 001: the original Tracklane tables.
-- Written with IF ... IS NULL guards because databases created before TRK-21 already
-- have these tables; on those, this migration changes nothing and is only recorded.
-- New migrations don't need guards: each one runs exactly once.

IF OBJECT_ID(N'dbo.Meta') IS NULL CREATE TABLE dbo.Meta (
  [Key]   nvarchar(50)  NOT NULL PRIMARY KEY,
  [Value] nvarchar(400) NULL)
GO

IF OBJECT_ID(N'dbo.Members') IS NULL CREATE TABLE dbo.Members (
  Id        nvarchar(40)  NOT NULL PRIMARY KEY,
  Name      nvarchar(200) NOT NULL,
  Color     nvarchar(20)  NULL,
  CreatedAt bigint        NOT NULL,
  UpdatedAt bigint        NOT NULL)
GO

IF OBJECT_ID(N'dbo.Labels') IS NULL CREATE TABLE dbo.Labels (
  Id        nvarchar(40)  NOT NULL PRIMARY KEY,
  Name      nvarchar(100) NOT NULL,
  Color     nvarchar(20)  NULL,
  CreatedAt bigint        NOT NULL,
  UpdatedAt bigint        NOT NULL)
GO

IF OBJECT_ID(N'dbo.Projects') IS NULL CREATE TABLE dbo.Projects (
  Id          nvarchar(40)  NOT NULL PRIMARY KEY,
  Name        nvarchar(200) NOT NULL,
  Description nvarchar(max) NULL,
  Status      nvarchar(20)  NOT NULL CONSTRAINT DF_Projects_Status DEFAULT 'planned'
              CONSTRAINT CK_Projects_Status CHECK (Status IN ('planned','in_progress','paused','completed')),
  LeadId      nvarchar(40)  NULL CONSTRAINT FK_Projects_Lead REFERENCES dbo.Members(Id),
  TargetDate  date          NULL,
  Color       nvarchar(20)  NULL,
  CreatedAt   bigint        NOT NULL,
  UpdatedAt   bigint        NOT NULL)
GO

IF OBJECT_ID(N'dbo.Issues') IS NULL CREATE TABLE dbo.Issues (
  Id          nvarchar(40)  NOT NULL PRIMARY KEY,
  Number      int           NOT NULL CONSTRAINT UQ_Issues_Number UNIQUE,
  Title       nvarchar(500) NOT NULL,
  Description nvarchar(max) NULL,
  Status      nvarchar(20)  NOT NULL CONSTRAINT DF_Issues_Status DEFAULT 'todo'
              CONSTRAINT CK_Issues_Status CHECK (Status IN ('backlog','todo','in_progress','in_review','done','canceled')),
  Priority    tinyint       NOT NULL CONSTRAINT DF_Issues_Priority DEFAULT 0
              CONSTRAINT CK_Issues_Priority CHECK (Priority BETWEEN 0 AND 4),
  AssigneeId  nvarchar(40)  NULL CONSTRAINT FK_Issues_Assignee REFERENCES dbo.Members(Id),
  ProjectId   nvarchar(40)  NULL CONSTRAINT FK_Issues_Project  REFERENCES dbo.Projects(Id),
  DueDate     date          NULL,
  CreatorId   nvarchar(40)  NULL CONSTRAINT FK_Issues_Creator  REFERENCES dbo.Members(Id),
  CreatedAt   bigint        NOT NULL,
  UpdatedAt   bigint        NOT NULL,
  INDEX IX_Issues_Status (Status),
  INDEX IX_Issues_Assignee (AssigneeId),
  INDEX IX_Issues_Project (ProjectId))
GO

IF OBJECT_ID(N'dbo.IssueLabels') IS NULL CREATE TABLE dbo.IssueLabels (
  IssueId nvarchar(40) NOT NULL CONSTRAINT FK_IssueLabels_Issue REFERENCES dbo.Issues(Id) ON DELETE CASCADE,
  LabelId nvarchar(40) NOT NULL CONSTRAINT FK_IssueLabels_Label REFERENCES dbo.Labels(Id) ON DELETE CASCADE,
  CONSTRAINT PK_IssueLabels PRIMARY KEY (IssueId, LabelId))
GO

IF OBJECT_ID(N'dbo.Comments') IS NULL CREATE TABLE dbo.Comments (
  Id        nvarchar(40)  NOT NULL PRIMARY KEY,
  Kind      nvarchar(20)  NOT NULL CONSTRAINT DF_Comments_Kind DEFAULT 'comment'
            CONSTRAINT CK_Comments_Kind CHECK (Kind IN ('comment','activity')),
  IssueId   nvarchar(40)  NOT NULL CONSTRAINT FK_Comments_Issue  REFERENCES dbo.Issues(Id) ON DELETE CASCADE,
  AuthorId  nvarchar(40)  NULL CONSTRAINT FK_Comments_Author REFERENCES dbo.Members(Id),
  Body      nvarchar(max) NULL,
  Field     nvarchar(40)  NULL,
  FromValue nvarchar(200) NULL,
  ToValue   nvarchar(200) NULL,
  CreatedAt bigint        NOT NULL,
  UpdatedAt bigint        NOT NULL,
  INDEX IX_Comments_Issue (IssueId))
GO
