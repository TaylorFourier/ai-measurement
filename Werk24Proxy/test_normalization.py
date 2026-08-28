import unittest

from normalization import normalize_messages


class NormalizationTests(unittest.TestCase):
    def test_features_and_metadata_are_mapped_to_stable_contract(self):
        messages = [
            {
                "request_id": "request-1",
                "payload_dict": {
                    "ask_version": "v2",
                    "ask_type": "FEATURES",
                    "dimensions": [
                        {"reference_id": 7, "label": "Ø30 H7", "confidence": 0.93}
                    ],
                    "threads": [{"reference_id": 8, "raw_ocr": "M5×0.8—6H"}],
                    "bores": [],
                    "chamfers": [],
                    "gdnts": [],
                    "radii": [],
                    "roughnesses": [],
                },
            },
            {
                "request_id": "request-1",
                "payload_dict": {
                    "ask_version": "v2",
                    "ask_type": "META_DATA",
                    "identifiers": [
                        {"identifier_type": "DRAWING_NUMBER", "value": "WK2401"}
                    ],
                    "designation": [{"value": "ADAPTER"}],
                    "material_options": [
                        {"material_combination": [{"designation": "20MnCr5"}]}
                    ],
                    "languages": ["ENG"],
                },
            },
        ]

        result = normalize_messages(messages)

        self.assertEqual(result["request_id"], "request-1")
        self.assertEqual([item["category"] for item in result["features"]], ["dimension", "thread"])
        self.assertIn("Ø30 H7", [item["label"] for item in result["features"]])
        self.assertIn("WK2401", [item["value"] for item in result["metadata"]])
        self.assertIn("20MnCr5", [item["value"] for item in result["metadata"]])

    def test_duplicates_and_exceptions_are_preserved_once(self):
        message = {
            "request_id": "request-2",
            "exceptions": [
                {"exception_level": "WARNING", "exception_type": "DRAWING_RESOLUTION_TOO_LOW"}
            ],
            "payload_dict": {
                "ask_version": "v2",
                "ask_type": "FEATURES",
                "dimensions": [{"reference_id": 1, "label": "10 ±0.1"}],
            },
        }

        result = normalize_messages([message, message])

        self.assertEqual(len(result["features"]), 1)
        self.assertEqual(result["warnings"], ["DRAWING_RESOLUTION_TOO_LOW"])


if __name__ == "__main__":
    unittest.main()
