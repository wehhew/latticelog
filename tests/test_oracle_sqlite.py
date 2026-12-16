"""Heterogeneous Layer-1 ground-truth calibration using Python stdlib `sqlite3`.

Independently computes exact ground-truth outputs via SQLite recursive CTEs,
stratified NOT EXISTS, grouped aggregations, and chained aggregations on the
exact same 5 datasets mirrored in `datalog/oracle_groundtruth_wbtest.mbt`.
"""

from __future__ import annotations

import sqlite3
import unittest


class SqliteRecursiveCteGroundTruthTests(unittest.TestCase):
    def setUp(self) -> None:
        self.conn = sqlite3.connect(":memory:")

    def tearDown(self) -> None:
        self.conn.close()

    def test_case1_cyclic_transitive_closure(self) -> None:
        cur = self.conn.cursor()
        cur.execute("CREATE TABLE Edge(a TEXT, b TEXT)")
        cur.executemany(
            "INSERT INTO Edge VALUES (?, ?)",
            [("a", "b"), ("b", "c"), ("c", "a"), ("c", "d")],
        )
        rows = cur.execute(
            """
            WITH RECURSIVE Reach(x, y) AS (
                SELECT a, b FROM Edge
                UNION
                SELECT r.x, e.b FROM Reach r JOIN Edge e ON r.y = e.a
            )
            SELECT x, y FROM Reach ORDER BY x, y
            """
        ).fetchall()
        expected = [
            ("a", "a"), ("a", "b"), ("a", "c"), ("a", "d"),
            ("b", "a"), ("b", "b"), ("b", "c"), ("b", "d"),
            ("c", "a"), ("c", "b"), ("c", "c"), ("c", "d"),
        ]
        self.assertEqual(rows, expected)

    def test_case2_same_generation(self) -> None:
        cur = self.conn.cursor()
        cur.execute("CREATE TABLE Parent(p TEXT, c TEXT)")
        cur.executemany(
            "INSERT INTO Parent VALUES (?, ?)",
            [
                ("r", "a"), ("r", "b"),
                ("a", "c"), ("a", "d"),
                ("b", "e"),
                ("c", "f"), ("e", "g"),
            ],
        )
        rows = cur.execute(
            """
            WITH RECURSIVE Sg(x, y) AS (
                SELECT p1.c, p2.c FROM Parent p1 JOIN Parent p2 ON p1.p = p2.p
                UNION
                SELECT p1.c, p2.c
                FROM Sg s
                JOIN Parent p1 ON p1.p = s.x
                JOIN Parent p2 ON p2.p = s.y
            )
            SELECT x, y FROM Sg ORDER BY x, y
            """
        ).fetchall()
        expected = [
            ("a", "a"), ("a", "b"), ("b", "a"), ("b", "b"),
            ("c", "c"), ("c", "d"), ("c", "e"),
            ("d", "c"), ("d", "d"), ("d", "e"),
            ("e", "c"), ("e", "d"), ("e", "e"),
            ("f", "f"), ("f", "g"),
            ("g", "f"), ("g", "g"),
        ]
        self.assertEqual(rows, expected)

    def test_case3_stratified_negation_unreachable(self) -> None:
        cur = self.conn.cursor()
        cur.execute("CREATE TABLE Node(n TEXT)")
        cur.execute("CREATE TABLE Edge(a TEXT, b TEXT)")
        cur.executemany("INSERT INTO Node VALUES (?)", [("a",), ("b",), ("c",), ("d",), ("e",)])
        cur.executemany("INSERT INTO Edge VALUES (?, ?)", [("a", "b"), ("b", "c"), ("d", "e")])
        rows = cur.execute(
            """
            WITH RECURSIVE ReachFromA(x) AS (
                SELECT 'a'
                UNION
                SELECT e.b FROM ReachFromA r JOIN Edge e ON r.x = e.a
            )
            SELECT n FROM Node
            WHERE NOT EXISTS (SELECT 1 FROM ReachFromA r WHERE r.x = Node.n)
            ORDER BY n
            """
        ).fetchall()
        self.assertEqual(rows, [("d",), ("e",)])

    def test_case4_grouped_aggregation_with_empty_group(self) -> None:
        cur = self.conn.cursor()
        cur.execute("CREATE TABLE Dept(d TEXT)")
        cur.execute("CREATE TABLE Emp(d TEXT, name TEXT, sal INTEGER)")
        cur.executemany("INSERT INTO Dept VALUES (?)", [("eng",), ("hr",), ("empty",)])
        cur.executemany(
            "INSERT INTO Emp VALUES (?, ?, ?)",
            [("eng", "alice", 100), ("eng", "bob", 150), ("hr", "carol", 80)],
        )
        # count & sum emit 0 for empty group; min & max skip empty group
        count_sum = cur.execute(
            """
            SELECT d.d, COUNT(e.name), COALESCE(SUM(e.sal), 0)
            FROM Dept d LEFT JOIN Emp e ON d.d = e.d
            GROUP BY d.d ORDER BY d.d
            """
        ).fetchall()
        self.assertEqual(
            count_sum,
            [("empty", 0, 0), ("eng", 2, 250), ("hr", 1, 80)],
        )
        min_max = cur.execute(
            """
            SELECT d.d, MIN(e.sal), MAX(e.sal)
            FROM Dept d JOIN Emp e ON d.d = e.d
            GROUP BY d.d ORDER BY d.d
            """
        ).fetchall()
        self.assertEqual(
            min_max,
            [("eng", 100, 150), ("hr", 80, 80)],
        )

    def test_case5_chained_aggregation(self) -> None:
        cur = self.conn.cursor()
        cur.execute("CREATE TABLE Node(x INTEGER)")
        cur.execute("CREATE TABLE Edge(u INTEGER, v INTEGER)")
        cur.executemany("INSERT INTO Node VALUES (?)", [(0,), (1,), (2,), (3,)])
        cur.executemany(
            "INSERT INTO Edge VALUES (?, ?)",
            [(0, 1), (0, 2), (1, 2), (2, 3), (3, 0), (3, 1), (3, 2)],
        )
        # For each x: n = out-degree(x), y = n + 1, m = count of Edge(y, _)
        rows = cur.execute(
            """
            WITH Deg(x, n) AS (
                SELECT nd.x, COUNT(e.v)
                FROM Node nd LEFT JOIN Edge e ON nd.x = e.u
                GROUP BY nd.x
            )
            SELECT d.x, d.n, (SELECT COUNT(*) FROM Edge e2 WHERE e2.u = d.n + 1) AS m
            FROM Deg d
            ORDER BY d.x
            """
        ).fetchall()
        # x=0: n=2, y=3 -> outdeg(3)=3
        # x=1: n=1, y=2 -> outdeg(2)=1
        # x=2: n=1, y=2 -> outdeg(2)=1
        # x=3: n=3, y=4 -> outdeg(4)=0
        self.assertEqual(rows, [(0, 2, 3), (1, 1, 1), (2, 1, 1), (3, 3, 0)])


if __name__ == "__main__":
    unittest.main()
