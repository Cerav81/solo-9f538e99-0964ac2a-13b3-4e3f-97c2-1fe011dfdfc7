-- 源库固定结构：制品目录（只允许对这四张固定列做增/改/删，不允许 DDL）
--
-- 建表与示例数据播种只在“表尚不存在”时发生一次：
-- 应用每次启动都会重放本脚本做幂等校验，但绝不因为表暂时为空就重新播种
-- （恢复功能可以把目录恢复为空，重启不能凭空插入示例行）。
DO $$
BEGIN
    IF to_regclass('public.artifacts') IS NULL THEN
        CREATE TABLE artifacts (
            artifact_no  INTEGER PRIMARY KEY,
            service_name TEXT    NOT NULL,
            version      TEXT    NOT NULL,
            sha256       TEXT    NOT NULL
        );
        INSERT INTO artifacts (artifact_no, service_name, version, sha256)
        VALUES
            (1001, 'billing-gateway', '1.4.2', 'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90'),
            (1002, 'risk-engine',      '2.7.0', '0f1e2d3c4b5a69788796a5b4c3d2e1f009182736455463728190aabbccddeeff'),
            (1003, 'notify-hub',       '0.9.3', 'ffeeddccbbaa9988776655443322110099887766554433221100998877665544');
    END IF;
END;
$$;

-- 目录变更序号：任何普通 INSERT/UPDATE/DELETE 都自增。
-- 恢复预览用它识别“新增后又删除”这类内容净零的并发修改，从而整次拒绝。
-- 序列不是表，对它的写入不进入逻辑解码，因此不会污染捕获到的历史。
CREATE SEQUENCE IF NOT EXISTS artifact_directory_seq;

-- 幂等创建触发器：已存在则跳过，避免每次启动重复加表锁。
DO $$
BEGIN
    IF to_regprocedure('artifact_directory_touch()') IS NULL THEN
        EXECUTE $fn$
            CREATE FUNCTION artifact_directory_touch() RETURNS trigger
            LANGUAGE plpgsql AS $body$
            BEGIN
                PERFORM nextval('artifact_directory_seq');
                RETURN NULL;
            END;
            $body$;
        $fn$;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgname = 'artifact_directory_touch_trg'
          AND tgrelid = 'artifacts'::regclass
    ) THEN
        CREATE TRIGGER artifact_directory_touch_trg
        AFTER INSERT OR UPDATE OR DELETE ON artifacts
        FOR EACH STATEMENT EXECUTE FUNCTION artifact_directory_touch();
    END IF;
END;
$$;
