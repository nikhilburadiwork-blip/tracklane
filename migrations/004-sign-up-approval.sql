-- 004: sign-up with admin approval (TRK-34).
-- People who request an account are stored like any member, but with ApprovalPending = 1
-- until an admin approves them; they can't sign in before that.

ALTER TABLE dbo.Members ADD ApprovalPending bit NOT NULL CONSTRAINT DF_Members_ApprovalPending DEFAULT 0
GO

-- Sign-up is on unless an admin switches it off in Settings > Workspace
IF NOT EXISTS (SELECT 1 FROM dbo.Meta WHERE [Key] = 'allowSignup')
  INSERT INTO dbo.Meta ([Key], [Value]) VALUES ('allowSignup', 'true')
GO
