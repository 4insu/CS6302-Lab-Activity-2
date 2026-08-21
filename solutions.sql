CREATE SCHEMA lab_activity_2;
USE lab_activity_2;

CREATE TABLE staging_eventlog (
    OrderRequestorID VARCHAR(20) NOT NULL,
    OrderID           VARCHAR(20) NOT NULL,
    PartnerID         VARCHAR(20) NOT NULL DEFAULT '',   -- '' = not yet assigned
    PINCode           VARCHAR(10) NOT NULL,
    Status            VARCHAR(30) NOT NULL,
    Timestamp         DATETIME    NOT NULL
) ENGINE = InnoDB;

LOAD DATA LOCAL INFILE 'C:/Users/HP/Downloads/delivery_data_100k_expanded_pins.csv'
INTO TABLE staging_eventlog
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\r\n'
IGNORE 1 ROWS
(OrderRequestorID, OrderID, PartnerID, PINCode, Status, Timestamp);

CREATE INDEX idx_stg_orderid            ON staging_eventlog (OrderID);
CREATE INDEX idx_stg_orderid_status_ts  ON staging_eventlog (OrderID, Status, Timestamp);
CREATE INDEX idx_stg_status             ON staging_eventlog (Status);
CREATE INDEX idx_stg_requestor          ON staging_eventlog (OrderRequestorID);

CREATE TABLE deliverystatistics (
    StatID                   INT           NOT NULL AUTO_INCREMENT,
    PINCode                 VARCHAR(10)   NOT NULL,
    PartnerID                VARCHAR(20)   NULL,           -- NULL = never assigned (order cancelled pre-assignment)
    MonthofOrder             TINYINT       NOT NULL,
    YearofOrder               SMALLINT      NOT NULL,
    TotalOrders               INT           NOT NULL DEFAULT 0,
    TotalPendingAssignment    INT           NOT NULL DEFAULT 0,
    TotalAccepted              INT           NOT NULL DEFAULT 0,
    TotalHeadingforPickup      INT           NOT NULL DEFAULT 0,
    TotalArrivedatPickup       INT           NOT NULL DEFAULT 0,
    TotalPickedUp               INT           NOT NULL DEFAULT 0,
    TotalOutforDelivery          INT           NOT NULL DEFAULT 0,
    TotalArrivedatDoorStep        INT           NOT NULL DEFAULT 0,
    TotalDelivered                 INT           NOT NULL DEFAULT 0,
    TotalDropped                    INT           NOT NULL DEFAULT 0,
    TotalDelayedatPickup             INT           NOT NULL DEFAULT 0,
    TotalDeliveryFailed               INT           NOT NULL DEFAULT 0,
    TotalReturningtoStore              INT           NOT NULL DEFAULT 0,
    TotalReturned                       INT           NOT NULL DEFAULT 0,
    TotalCancelled                       INT           NOT NULL DEFAULT 0,
    TimetoAccept               DECIMAL(10,2) NULL,
    TimetoPickup                DECIMAL(10,2) NULL,
    TimetoArriveatDoorStep       DECIMAL(10,2) NULL,
    TimetoDeliver                  DECIMAL(10,2) NULL,
    PRIMARY KEY (StatID),
    UNIQUE KEY uq_delivery_group (PINCode, PartnerID, MonthofOrder, YearofOrder)
) ENGINE = InnoDB;

DELIMITER $$
 
CREATE PROCEDURE PopulateDeliveryStatistics()
BEGIN
    -- ---- variable / cursor / handler declarations (must be first) ----
    DECLARE done            INT DEFAULT FALSE;
    DECLARE v_orderid       VARCHAR(20);
    DECLARE v_pending_ts    DATETIME;
    DECLARE v_accepted_ts   DATETIME;
    DECLARE v_pickedup_ts   DATETIME;
    DECLARE v_arrived_ts    DATETIME;
    DECLARE v_delivered_ts  DATETIME;
    DECLARE v_t_accept      INT;
    DECLARE v_t_pickup      INT;
    DECLARE v_t_arrive      INT;
    DECLARE v_t_deliver     INT;
 
    DECLARE order_cursor CURSOR FOR SELECT OrderID FROM tmp_first_pending;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = TRUE;
 
    -- ---- Step 0: make the procedure safely re-runnable ----
    TRUNCATE TABLE deliverystatistics;
    DROP TEMPORARY TABLE IF EXISTS tmp_first_pending;
    DROP TEMPORARY TABLE IF EXISTS tmp_final_partner;
    DROP TEMPORARY TABLE IF EXISTS tmp_order_meta;
    DROP TEMPORARY TABLE IF EXISTS tmp_order_metrics;
    DROP TEMPORARY TABLE IF EXISTS tmp_status_counts;
    DROP TEMPORARY TABLE IF EXISTS tmp_time_metrics;
 
    -- ---- Step 1: order-level grouping keys (set-based) ----
    -- First PendingAssignment event per order -> placement time + PIN
    CREATE TEMPORARY TABLE tmp_first_pending AS
    SELECT t.OrderID, t.PINCode, t.Timestamp AS first_pending_ts
    FROM (
        SELECT OrderID, PINCode, Timestamp,
               ROW_NUMBER() OVER (PARTITION BY OrderID ORDER BY Timestamp ASC) AS rn
        FROM staging_eventlog
        WHERE Status = 'PendingAssignment'
    ) t
    WHERE t.rn = 1;
 
    ALTER TABLE tmp_first_pending ADD PRIMARY KEY (OrderID);
 
    -- Final partner attribution rule: the PartnerID on the chronologically
    -- LAST event of the order's lifecycle (see readme.md, Assumption 3).
    CREATE TEMPORARY TABLE tmp_final_partner AS
    SELECT t.OrderID,
           NULLIF(t.PartnerID, '') AS FinalPartnerID
    FROM (
        SELECT OrderID, PartnerID,
               ROW_NUMBER() OVER (PARTITION BY OrderID ORDER BY Timestamp DESC) AS rn
        FROM staging_eventlog
    ) t
    WHERE t.rn = 1;
 
    ALTER TABLE tmp_final_partner ADD PRIMARY KEY (OrderID);
 
    CREATE TEMPORARY TABLE tmp_order_meta AS
    SELECT fp.OrderID,
           fp.PINCode,
           fpn.FinalPartnerID AS PartnerID,
           MONTH(fp.first_pending_ts) AS MonthofOrder,
           YEAR(fp.first_pending_ts)  AS YearofOrder
    FROM tmp_first_pending fp
    JOIN tmp_final_partner fpn ON fpn.OrderID = fp.OrderID;
 
    ALTER TABLE tmp_order_meta ADD PRIMARY KEY (OrderID);
    ALTER TABLE tmp_order_meta ADD INDEX idx_meta_keys (PINCode, PartnerID, MonthofOrder, YearofOrder);
 
    -- ---- Step 2: per-order sequence-dependent time metrics (CURSOR) ----
    CREATE TEMPORARY TABLE tmp_order_metrics (
        OrderID                  VARCHAR(20) PRIMARY KEY,
        TimeToAccept             INT NULL,
        TimeToPickup              INT NULL,
        TimeToArriveAtDoorStep     INT NULL,
        TimeToDeliver                INT NULL
    );
 
    OPEN order_cursor;
 
    read_loop: LOOP
        FETCH order_cursor INTO v_orderid;
        IF done THEN
            LEAVE read_loop;
        END IF;
 
        SET v_accepted_ts = NULL, v_pickedup_ts = NULL, v_arrived_ts = NULL, v_delivered_ts = NULL;
        SET v_t_accept = NULL, v_t_pickup = NULL, v_t_arrive = NULL, v_t_deliver = NULL;
 
        SELECT first_pending_ts INTO v_pending_ts
        FROM tmp_first_pending WHERE OrderID = v_orderid;
 
        -- PendingAssignment -> next Accepted
        SELECT MIN(Timestamp) INTO v_accepted_ts
        FROM staging_eventlog
        WHERE OrderID = v_orderid AND Status = 'Accepted' AND Timestamp >= v_pending_ts;
 
        IF v_accepted_ts IS NOT NULL THEN
            SET v_t_accept = TIMESTAMPDIFF(MINUTE, v_pending_ts, v_accepted_ts);
 
            -- Accepted -> next PickedUp
            SELECT MIN(Timestamp) INTO v_pickedup_ts
            FROM staging_eventlog
            WHERE OrderID = v_orderid AND Status = 'PickedUp' AND Timestamp >= v_accepted_ts;
 
            IF v_pickedup_ts IS NOT NULL THEN
                SET v_t_pickup = TIMESTAMPDIFF(MINUTE, v_accepted_ts, v_pickedup_ts);
 
                -- PickedUp -> next ArrivedatDoorStep
                SELECT MIN(Timestamp) INTO v_arrived_ts
                FROM staging_eventlog
                WHERE OrderID = v_orderid AND Status = 'ArrivedatDoorStep' AND Timestamp >= v_pickedup_ts;
 
                IF v_arrived_ts IS NOT NULL THEN
                    SET v_t_arrive = TIMESTAMPDIFF(MINUTE, v_pickedup_ts, v_arrived_ts);
                END IF;
            END IF;
        END IF;
 
        -- First PendingAssignment -> Delivered (end-to-end)
        SELECT MIN(Timestamp) INTO v_delivered_ts
        FROM staging_eventlog
        WHERE OrderID = v_orderid AND Status = 'Delivered' AND Timestamp >= v_pending_ts;
 
        IF v_delivered_ts IS NOT NULL THEN
            SET v_t_deliver = TIMESTAMPDIFF(MINUTE, v_pending_ts, v_delivered_ts);
        END IF;
 
        INSERT INTO tmp_order_metrics
        VALUES (v_orderid, v_t_accept, v_t_pickup, v_t_arrive, v_t_deliver);
 
    END LOOP;
 
    CLOSE order_cursor;
 
    -- ---- Step 3: status-event counts per group (set-based, GROUP BY) ----
    CREATE TEMPORARY TABLE tmp_status_counts AS
    SELECT
        m.PINCode, m.PartnerID, m.MonthofOrder, m.YearofOrder,
        COUNT(DISTINCT m.OrderID)                    AS TotalOrders,
        SUM(s.Status = 'PendingAssignment')           AS TotalPendingAssignment,
        SUM(s.Status = 'Accepted')                     AS TotalAccepted,
        SUM(s.Status = 'HeadingforPickup')              AS TotalHeadingforPickup,
        SUM(s.Status = 'ArrivedatPickup')                AS TotalArrivedatPickup,
        SUM(s.Status = 'PickedUp')                        AS TotalPickedUp,
        SUM(s.Status = 'OutforDelivery')                   AS TotalOutforDelivery,
        SUM(s.Status = 'ArrivedatDoorStep')                 AS TotalArrivedatDoorStep,
        SUM(s.Status = 'Delivered')                          AS TotalDelivered,
        SUM(s.Status = 'Dropped')                             AS TotalDropped,
        SUM(s.Status = 'DelayedatPickup')                      AS TotalDelayedatPickup,
        SUM(s.Status = 'DeliveryFailed')                        AS TotalDeliveryFailed,
        SUM(s.Status = 'ReturningtoStore')                       AS TotalReturningtoStore,
        SUM(s.Status = 'Returned')                                AS TotalReturned,
        SUM(s.Status = 'Cancelled')                                AS TotalCancelled
    FROM tmp_order_meta m
    JOIN staging_eventlog s ON s.OrderID = m.OrderID
    GROUP BY m.PINCode, m.PartnerID, m.MonthofOrder, m.YearofOrder;
 
    -- ---- Step 4: average time metrics per group (set-based, AVG) ----
    CREATE TEMPORARY TABLE tmp_time_metrics AS
    SELECT
        m.PINCode, m.PartnerID, m.MonthofOrder, m.YearofOrder,
        ROUND(AVG(tm.TimeToAccept), 2)             AS TimetoAccept,
        ROUND(AVG(tm.TimeToPickup), 2)              AS TimetoPickup,
        ROUND(AVG(tm.TimeToArriveAtDoorStep), 2)     AS TimetoArriveatDoorStep,
        ROUND(AVG(tm.TimeToDeliver), 2)               AS TimetoDeliver
    FROM tmp_order_meta m
    JOIN tmp_order_metrics tm ON tm.OrderID = m.OrderID
    GROUP BY m.PINCode, m.PartnerID, m.MonthofOrder, m.YearofOrder;
 
    -- ---- Step 5: final load ----
    INSERT INTO deliverystatistics (
        PINCode, PartnerID, MonthofOrder, YearofOrder,
        TotalOrders, TotalPendingAssignment, TotalAccepted, TotalHeadingforPickup,
        TotalArrivedatPickup, TotalPickedUp, TotalOutforDelivery, TotalArrivedatDoorStep,
        TotalDelivered, TotalDropped, TotalDelayedatPickup, TotalDeliveryFailed,
        TotalReturningtoStore, TotalReturned, TotalCancelled,
        TimetoAccept, TimetoPickup, TimetoArriveatDoorStep, TimetoDeliver
    )
    SELECT
        sc.PINCode, sc.PartnerID, sc.MonthofOrder, sc.YearofOrder,
        sc.TotalOrders, sc.TotalPendingAssignment, sc.TotalAccepted, sc.TotalHeadingforPickup,
        sc.TotalArrivedatPickup, sc.TotalPickedUp, sc.TotalOutforDelivery, sc.TotalArrivedatDoorStep,
        sc.TotalDelivered, sc.TotalDropped, sc.TotalDelayedatPickup, sc.TotalDeliveryFailed,
        sc.TotalReturningtoStore, sc.TotalReturned, sc.TotalCancelled,
        tmet.TimetoAccept, tmet.TimetoPickup, tmet.TimetoArriveatDoorStep, tmet.TimetoDeliver
    FROM tmp_status_counts sc
    JOIN tmp_time_metrics tmet
      ON  sc.PINCode <=> tmet.PINCode
      AND sc.PartnerID <=> tmet.PartnerID
      AND sc.MonthofOrder = tmet.MonthofOrder
      AND sc.YearofOrder = tmet.YearofOrder;
 
    -- ---- cleanup ----
    DROP TEMPORARY TABLE IF EXISTS tmp_first_pending;
    DROP TEMPORARY TABLE IF EXISTS tmp_final_partner;
    DROP TEMPORARY TABLE IF EXISTS tmp_order_meta;
    DROP TEMPORARY TABLE IF EXISTS tmp_order_metrics;
    DROP TEMPORARY TABLE IF EXISTS tmp_status_counts;
    DROP TEMPORARY TABLE IF EXISTS tmp_time_metrics;
 
END$$
 
DELIMITER ;

CREATE TABLE requestorstatistics (
    OrderRequestorID       VARCHAR(20)   NOT NULL PRIMARY KEY,
    TotalOrdersPlaced       INT           NOT NULL DEFAULT 0,
    TotalDelivered            INT           NOT NULL DEFAULT 0,
    TotalCancelled              INT           NOT NULL DEFAULT 0,
    TotalDeliveryFailed           INT           NOT NULL DEFAULT 0,
    CancellationRate               DECIMAL(5,2)  NULL,
    FailureRate                      DECIMAL(5,2)  NULL,
    AvgTimeToDeliver                   DECIMAL(10,2) NULL,
    MostUsedPIN                          VARCHAR(10)   NULL,
    MostFrequentPartnerID                  VARCHAR(20)   NULL
) ENGINE = InnoDB;

DELIMITER $$
 
CREATE PROCEDURE PopulateRequestorStatistics()
BEGIN
    TRUNCATE TABLE requestorstatistics;
 
    DROP TEMPORARY TABLE IF EXISTS tmp_req_orders;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_pending;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_delivered;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_flags;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_delivery_time;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_pin_counts;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_partner_counts;
 
    -- one row per (requestor, order)
    CREATE TEMPORARY TABLE tmp_req_orders AS
    SELECT DISTINCT OrderRequestorID, OrderID FROM staging_eventlog;
    ALTER TABLE tmp_req_orders ADD INDEX idx_ro_order (OrderID);
    ALTER TABLE tmp_req_orders ADD INDEX idx_ro_req (OrderRequestorID);
 
    CREATE TEMPORARY TABLE tmp_req_pending AS
    SELECT OrderID, MIN(Timestamp) AS pending_ts
    FROM staging_eventlog WHERE Status = 'PendingAssignment'
    GROUP BY OrderID;
    ALTER TABLE tmp_req_pending ADD PRIMARY KEY (OrderID);
 
    CREATE TEMPORARY TABLE tmp_req_delivered AS
    SELECT OrderID, MIN(Timestamp) AS delivered_ts
    FROM staging_eventlog WHERE Status = 'Delivered'
    GROUP BY OrderID;
    ALTER TABLE tmp_req_delivered ADD PRIMARY KEY (OrderID);
 
    -- per-order outcome flags, rolled up to requestor level
    CREATE TEMPORARY TABLE tmp_req_flags AS
    SELECT ro.OrderRequestorID, ro.OrderID,
           MAX(s.Status = 'Delivered')      AS is_delivered,
           MAX(s.Status = 'Cancelled')       AS is_cancelled,
           MAX(s.Status = 'DeliveryFailed')   AS is_failed
    FROM tmp_req_orders ro
    JOIN staging_eventlog s ON s.OrderID = ro.OrderID
    GROUP BY ro.OrderRequestorID, ro.OrderID;
    ALTER TABLE tmp_req_flags ADD INDEX idx_flags_req (OrderRequestorID);
 
    -- avg end-to-end delivery time per requestor (only orders that reached Delivered)
    CREATE TEMPORARY TABLE tmp_req_delivery_time AS
    SELECT ro.OrderRequestorID,
           ROUND(AVG(TIMESTAMPDIFF(MINUTE, p.pending_ts, d.delivered_ts)), 2) AS avg_ttd
    FROM tmp_req_orders ro
    JOIN tmp_req_pending p   ON p.OrderID = ro.OrderID
    JOIN tmp_req_delivered d ON d.OrderID = ro.OrderID
    GROUP BY ro.OrderRequestorID;
 
    -- most-used delivery PIN per requestor
    CREATE TEMPORARY TABLE tmp_req_pin_counts AS
    SELECT OrderRequestorID, PINCode, cnt, rn FROM (
        SELECT OrderRequestorID, PINCode, COUNT(*) AS cnt,
               ROW_NUMBER() OVER (PARTITION BY OrderRequestorID ORDER BY COUNT(*) DESC, PINCode ASC) AS rn
        FROM staging_eventlog
        GROUP BY OrderRequestorID, PINCode
    ) x WHERE rn = 1;
 
    -- most-frequently-assigned partner per requestor (ignore unassigned '')
    CREATE TEMPORARY TABLE tmp_req_partner_counts AS
    SELECT OrderRequestorID, PartnerID, cnt, rn FROM (
        SELECT OrderRequestorID, PartnerID, COUNT(*) AS cnt,
               ROW_NUMBER() OVER (PARTITION BY OrderRequestorID ORDER BY COUNT(*) DESC, PartnerID ASC) AS rn
        FROM staging_eventlog
        WHERE PartnerID <> ''
        GROUP BY OrderRequestorID, PartnerID
    ) x WHERE rn = 1;
 
    INSERT INTO requestorstatistics (
        OrderRequestorID, TotalOrdersPlaced, TotalDelivered, TotalCancelled, TotalDeliveryFailed,
        CancellationRate, FailureRate, AvgTimeToDeliver, MostUsedPIN, MostFrequentPartnerID
    )
    SELECT
        f.OrderRequestorID,
        COUNT(DISTINCT f.OrderID)                                       AS TotalOrdersPlaced,
        SUM(f.is_delivered)                                              AS TotalDelivered,
        SUM(f.is_cancelled)                                               AS TotalCancelled,
        SUM(f.is_failed)                                                   AS TotalDeliveryFailed,
        ROUND(SUM(f.is_cancelled) / COUNT(DISTINCT f.OrderID) * 100, 2)    AS CancellationRate,
        ROUND(SUM(f.is_failed)    / COUNT(DISTINCT f.OrderID) * 100, 2)     AS FailureRate,
        dt.avg_ttd                                                            AS AvgTimeToDeliver,
        pinc.PINCode                                                           AS MostUsedPIN,
        partc.PartnerID                                                        AS MostFrequentPartnerID
    FROM tmp_req_flags f
    LEFT JOIN tmp_req_delivery_time  dt    ON dt.OrderRequestorID = f.OrderRequestorID
    LEFT JOIN tmp_req_pin_counts     pinc  ON pinc.OrderRequestorID = f.OrderRequestorID
    LEFT JOIN tmp_req_partner_counts partc ON partc.OrderRequestorID = f.OrderRequestorID
    GROUP BY f.OrderRequestorID, dt.avg_ttd, pinc.PINCode, partc.PartnerID;
 
    DROP TEMPORARY TABLE IF EXISTS tmp_req_orders;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_pending;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_delivered;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_flags;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_delivery_time;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_pin_counts;
    DROP TEMPORARY TABLE IF EXISTS tmp_req_partner_counts;
 
END$$
 
DELIMITER ;

CALL PopulateDeliveryStatistics();
CALL PopulateRequestorStatistics();