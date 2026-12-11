-- 003: indexes for loading issues a page at a time (TRK-22).

-- "Recently updated" lists and the default order's tie-breaker
CREATE INDEX IX_Issues_UpdatedAt ON dbo.Issues (UpdatedAt DESC, Number DESC)
GO

-- Label filter and label usage counts (the primary key starts with IssueId, so it can't help here)
CREATE INDEX IX_IssueLabels_Label ON dbo.IssueLabels (LabelId, IssueId)
GO

-- Overview "Recent activity"
CREATE INDEX IX_Comments_CreatedAt ON dbo.Comments (CreatedAt DESC) INCLUDE (IssueId)
GO
