-- TRK-35: a read-only Viewer role next to Admin and Member
ALTER TABLE dbo.Members DROP CONSTRAINT CK_Members_Role
GO
ALTER TABLE dbo.Members ADD CONSTRAINT CK_Members_Role CHECK (Role IN ('admin', 'member', 'viewer'))
GO
