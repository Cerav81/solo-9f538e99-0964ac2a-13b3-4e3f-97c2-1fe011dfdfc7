"""恢复纯逻辑单元测试：python3 -m unittest tests.test_restore -v"""
import unittest

from app.restore import (
    diff_directories,
    directory_fingerprint,
    has_changes,
    normalize_rows,
    preview_token,
    source_state_signature,
)

A = {"artifact_no": 1, "service_name": "svc-a", "version": "1.0", "sha256": "a" * 64}
A_CHANGED = dict(A, version="2.0")
B = {"artifact_no": 2, "service_name": "svc-b", "version": "1.0", "sha256": "b" * 64}
C = {"artifact_no": 3, "service_name": "svc-c", "version": "1.0", "sha256": "c" * 64}


class FingerprintTest(unittest.TestCase):
    def test_order_independent(self):
        self.assertEqual(
            directory_fingerprint([A, B]), directory_fingerprint([B, A])
        )

    def test_content_sensitive(self):
        self.assertNotEqual(
            directory_fingerprint([A, B]), directory_fingerprint([A_CHANGED, B])
        )
        self.assertNotEqual(directory_fingerprint([A]), directory_fingerprint([]))

    def test_length_prefix_no_ambiguity(self):
        # 字段边界不能靠拼接歧义绕过
        x = {"artifact_no": 1, "service_name": "ab", "version": "c",
             "sha256": "d"}
        y = {"artifact_no": 1, "service_name": "a", "version": "bc",
             "sha256": "d"}
        self.assertNotEqual(directory_fingerprint([x]), directory_fingerprint([y]))

    def test_normalize_trims_and_types(self):
        rows = normalize_rows([
            {"artifact_no": "2", "service_name": "s", "version": "v",
             "sha256": "h", "extra": "ignored"},
        ])
        self.assertEqual(rows[0]["artifact_no"], 2)
        self.assertNotIn("extra", rows[0])


class DiffTest(unittest.TestCase):
    def test_insert_update_delete(self):
        target = [A_CHANGED, C]
        current = [A, B]
        diff = diff_directories(target, current)
        self.assertEqual([r["artifact_no"] for r in diff["insert"]], [3])
        self.assertEqual([r["artifact_no"] for r in diff["delete"]], [2])
        self.assertEqual([u["artifact_no"] for u in diff["update"]], [1])
        self.assertEqual(diff["update"][0]["changed_fields"], ["version"])
        self.assertEqual(diff["update"][0]["after"], A_CHANGED)
        self.assertEqual(diff["update"][0]["before"], A)
        self.assertTrue(has_changes(diff))

    def test_no_changes(self):
        diff = diff_directories([A, B], [B, A])
        self.assertFalse(has_changes(diff))

    def test_multi_field_update(self):
        after = dict(A, service_name="x", version="9", sha256="e" * 64)
        diff = diff_directories([after], [A])
        self.assertEqual(
            diff["update"][0]["changed_fields"],
            ["service_name", "version", "sha256"],
        )

    def test_same_number_reused_with_different_content(self):
        reborn = dict(A, service_name="reborn")
        diff = diff_directories([reborn], [A])
        self.assertEqual(len(diff["update"]), 1)
        self.assertEqual(len(diff["insert"]), 0)


class StateSignatureTest(unittest.TestCase):
    def test_detects_value_cycled_back(self):
        """预览后被改成别的值再改回原值：内容相同但 xmin/序号已变。"""
        base = source_state_signature([A], [(1, 100)], 5)
        cycled = source_state_signature([A], [(1, 200)], 8)
        self.assertNotEqual(base, cycled)

    def test_detects_insert_then_delete(self):
        """预览后新增又删除：内容净零但变更序号前进。"""
        base = source_state_signature([A], [(1, 100)], 5)
        churn = source_state_signature([A], [(1, 100)], 9)
        self.assertNotEqual(base, churn)

    def test_stable_when_nothing_changed(self):
        self.assertEqual(
            source_state_signature([A, B], [(1, 100), (2, 101)], 5),
            source_state_signature([B, A], [(2, 101), (1, 100)], 5),
        )

    def test_content_change_detected(self):
        self.assertNotEqual(
            source_state_signature([A], [(1, 100)], 5),
            source_state_signature([A_CHANGED], [(1, 100)], 5),
        )


class TokenTest(unittest.TestCase):
    def test_binds_all_inputs(self):
        t = preview_token("0/1", "t", "s")
        self.assertNotEqual(t, preview_token("0/2", "t", "s"))
        self.assertNotEqual(t, preview_token("0/1", "u", "s"))
        self.assertNotEqual(t, preview_token("0/1", "t", "u"))
        self.assertEqual(t, preview_token("0/1", "t", "s"))
        self.assertEqual(len(t), 64)


if __name__ == "__main__":
    unittest.main()
