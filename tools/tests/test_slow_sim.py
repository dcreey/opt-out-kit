import os, random, sys, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import slow_sim as S


class SlowSim(unittest.TestCase):
    def test_every_process_under_the_simulator_is_paused_and_nothing_else(self):
        table = [(1, 0), (100, 1), (101, 100), (102, 100), (103, 102), (200, 1), (201, 200)]
        self.assertEqual(S.descendants(table, 100), {100, 101, 102, 103})

    def test_pauses_stay_within_the_longest_and_some_are_long(self):
        rng = random.Random(1)
        cycles = [S.schedule(rng, 2.0) for _ in range(500)]
        self.assertTrue(all(0.2 <= run <= 1.5 and 0 < pause <= 2.0 for run, pause in cycles))
        self.assertTrue(any(pause > 1.5 for _, pause in cycles), "long pauses, like GitHub's")
        self.assertTrue(sum(pause < 0.2 for _, pause in cycles) > 100, "many short ones")

    def test_a_seed_repeats_a_run(self):
        self.assertEqual([S.schedule(random.Random(7), 2.0) for _ in range(3)], [S.schedule(random.Random(7), 2.0) for _ in range(3)])


if __name__ == "__main__":
    unittest.main()
