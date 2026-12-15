-- TRK-45: one issue blocks another. A row means "BlockerId blocks BlockedId".
-- Both keys point at dbo.Issues; SQL Server allows only one cascading path per table, so the
-- server removes an issue's links itself before deleting the issue.
CREATE TABLE dbo.IssueBlocks (
  BlockerId nvarchar(40) NOT NULL CONSTRAINT FK_IssueBlocks_Blocker REFERENCES dbo.Issues(Id),
  BlockedId nvarchar(40) NOT NULL CONSTRAINT FK_IssueBlocks_Blocked REFERENCES dbo.Issues(Id),
  CreatedBy nvarchar(40) NULL,
  CreatedAt bigint       NOT NULL,
  CONSTRAINT PK_IssueBlocks PRIMARY KEY (BlockerId, BlockedId),
  CONSTRAINT CK_IssueBlocks_NotSelf CHECK (BlockerId <> BlockedId))
GO
CREATE INDEX IX_IssueBlocks_Blocked ON dbo.IssueBlocks (BlockedId) INCLUDE (BlockerId)
GO
