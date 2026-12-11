-- 002: sign-in and roles (TRK-24).
-- Accounts live on Members; passwords are PBKDF2 hashes, never plain text.
-- Guarded like 001 because TRK-24 databases already have these columns.

IF COL_LENGTH('dbo.Members', 'Username') IS NULL ALTER TABLE dbo.Members ADD
  Username           nvarchar(40)   NULL,
  PasswordHash       varbinary(64)  NULL,
  PasswordSalt       varbinary(32)  NULL,
  PasswordIterations int            NULL,
  Role               nvarchar(20)   NOT NULL CONSTRAINT DF_Members_Role DEFAULT 'member',
  Active             bit            NOT NULL CONSTRAINT DF_Members_Active DEFAULT 1,
  MustChangePassword bit            NOT NULL CONSTRAINT DF_Members_MustChange DEFAULT 0
GO

IF OBJECT_ID(N'CK_Members_Role') IS NULL
  ALTER TABLE dbo.Members ADD CONSTRAINT CK_Members_Role CHECK (Role IN ('admin','member'))
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_Members_Username')
  CREATE UNIQUE INDEX UX_Members_Username ON dbo.Members (Username) WHERE Username IS NOT NULL
GO

IF OBJECT_ID(N'dbo.Sessions') IS NULL CREATE TABLE dbo.Sessions (
  TokenHash varbinary(32) NOT NULL PRIMARY KEY,   -- SHA-256 of the cookie value; the cookie itself is never stored
  MemberId  nvarchar(40)  NOT NULL CONSTRAINT FK_Sessions_Member REFERENCES dbo.Members(Id) ON DELETE CASCADE,
  CreatedAt bigint        NOT NULL,
  ExpiresAt bigint        NOT NULL,
  INDEX IX_Sessions_Member (MemberId))
GO
