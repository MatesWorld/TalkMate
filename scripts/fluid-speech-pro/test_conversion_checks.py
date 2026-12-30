import unittest

import numpy as np

from conversion_checks import check_decoder, check_encoder, check_tokens


class ConversionChecks(unittest.TestCase):
    def test_encoder_checks_valid_frames_only(self):
        reference = np.array([[[1., 2., 3.]]])
        check_encoder(np.array([[[1., 2., -100.]]]), 2, reference, 2)
        for actual in (-reference, reference * 0, reference * np.nan):
            with self.assertRaises(ValueError):
                check_encoder(actual, 2, reference, 2)
        with self.assertRaises(ValueError):
            check_encoder(reference, 1, reference, 2)

    def test_decoder_rejects_large_or_nonfinite_differences(self):
        check_decoder(np.array([0.01]), np.zeros(1))
        for value in (0.011, -0.02, np.nan, np.inf):
            with self.assertRaises(ValueError):
                check_decoder(np.array([value]), np.zeros(1))

    def test_token_agreement(self):
        check_tokens(198, 200)
        check_tokens(200, 200)
        for same in (0, 197):
            with self.assertRaises(ValueError):
                check_tokens(same, 200)

    def test_token_counts_must_be_possible(self):
        for same, steps in [(np.nan, 200), (np.inf, 200), (201, 200), (-1, 200),
                            (1, np.nan), (1, np.inf), (0, 0), (199.5, 200)]:
            with self.subTest(same=same, steps=steps), self.assertRaises(ValueError):
                check_tokens(same, steps)
