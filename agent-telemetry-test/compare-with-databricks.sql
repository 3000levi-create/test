-- Compares the CSV from Invoke-AgentIdEvents.ps1 with the logs in Databricks.
-- FILL IN every <...>. Our table and column names are not known yet; the comments show the usual Entra field names.
-- If you don't collect one of the four logs, delete its SELECT: its events then show as MISSING.
WITH events AS (
  SELECT *, CAST(UtcTime AS TIMESTAMP) AS event_time
  FROM read_files('<path to the CSV, such as /Volumes/catalog/schema/volume/AgentIdEvents.csv>', format => 'csv', header => true)
),
logs AS (
  SELECT 'AuditLogs' AS category,
         CAST(<audit_time_column> AS TIMESTAMP) AS log_time,        -- activityDateTime or time
         CAST(<audit_activity_column> AS STRING) AS activity,       -- activityDisplayName or operationName
         CAST(NULL AS STRING) AS app_id,
         lower(to_json(struct(*))) AS raw
  FROM <audit_table>
  UNION ALL
  SELECT 'SignInLogs',
         CAST(<signin_time_column> AS TIMESTAMP),                   -- createdDateTime or time
         'Sign-in',
         CAST(<signin_app_id_column> AS STRING),                    -- appId or properties.appId
         lower(to_json(struct(*)))
  FROM <signin_table>
  UNION ALL
  SELECT 'ServicePrincipalSignInLogs',
         CAST(<sp_signin_time_column> AS TIMESTAMP),                -- createdDateTime or time
         'Sign-in',
         CAST(<sp_signin_app_id_column> AS STRING),                 -- appId or properties.appId
         lower(to_json(struct(*)))
  FROM <sp_signin_table>
  UNION ALL
  SELECT 'MicrosoftGraphActivityLogs',
         CAST(<graph_time_column> AS TIMESTAMP),                    -- TimeGenerated or time
         'Graph request',
         CAST(<graph_app_id_column> AS STRING),                     -- appId or properties.appId
         lower(to_json(struct(*)))
  FROM <graph_activity_table>
)
SELECT e.EventNo, e.Event, e.event_time, e.LogCategory,
       CASE WHEN e.Result <> 'Triggered' THEN 'NOT TESTED'
            WHEN count(l.log_time) = 0 THEN 'MISSING'
            ELSE 'FOUND' END AS status,
       e.ExpectedActivity, e.ActivityNameStatus,
       concat_ws(', ', collect_set(l.activity)) AS activity_in_logs,
       min(l.log_time) AS first_log_time,
       e.Error
FROM events e
LEFT JOIN logs l
  ON l.category = e.LogCategory
 AND (
      -- Audit: the object or app ID appears in the record. Events are 30+ seconds apart, so this window fits only one.
      (e.LogCategory = 'AuditLogs'
        AND l.log_time BETWEEN e.event_time - INTERVAL 20 SECONDS AND e.event_time + INTERVAL 8 SECONDS
        AND (instr(l.raw, lower(nullif(e.ObjectId, ''))) > 0 OR instr(l.raw, lower(nullif(e.AppId, ''))) > 0))
      -- Blocked sign-in: must carry the 82018 error
   OR (e.LogCategory = 'SignInLogs'
        AND l.log_time BETWEEN e.event_time - INTERVAL 6 MINUTES AND e.event_time + INTERVAL 1 MINUTE
        AND lower(l.app_id) = lower(e.AppId) AND l.raw RLIKE '[^0-9a-f]82018[^0-9a-f]')
   OR (e.LogCategory = 'ServicePrincipalSignInLogs'
        AND l.log_time BETWEEN e.event_time - INTERVAL 2 MINUTES AND e.event_time + INTERVAL 2 MINUTES
        AND lower(l.app_id) = lower(e.AppId))
      -- Graph read: made by the agent, for the test user
   OR (e.LogCategory = 'MicrosoftGraphActivityLogs'
        AND l.log_time BETWEEN e.event_time - INTERVAL 2 MINUTES AND e.event_time + INTERVAL 2 MINUTES
        AND lower(l.app_id) = lower(e.AppId) AND instr(l.raw, lower(e.ObjectId)) > 0)
 )
GROUP BY e.EventNo, e.Event, e.event_time, e.LogCategory, e.Result, e.ExpectedActivity, e.ActivityNameStatus, e.Error
ORDER BY CAST(regexp_extract(e.EventNo, '[0-9]+', 0) AS INT), e.EventNo;
