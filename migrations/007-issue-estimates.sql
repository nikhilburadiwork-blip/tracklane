-- TRK-39: an optional estimate in hours on each issue, compared with the hours logged on timesheets.
ALTER TABLE dbo.Issues ADD EstimateHours decimal(6, 2) NULL
  CONSTRAINT CK_Issues_EstimateHours CHECK (EstimateHours > 0 AND EstimateHours <= 9999)
GO
