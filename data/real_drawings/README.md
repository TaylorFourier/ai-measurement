# Engineering and industrial drawing seed set

This directory contains a 50-file seed set selected for internal recognition-algorithm research and evaluation.

## Scope

- 40 real engineering standard plans from the Washington State Department of Transportation (WSDOT), used to define fabrication, installation, and construction methods.
- 10 official NIST industrial-mechanical benchmark drawings covering part geometry, holes, countersinks/counterbores, dimensions, datums, GD&T, sheet metal, and assembly-related parts.
- WSDOT source index: https://wsdot.wa.gov/engineering-standards/all-manuals-and-standards/standard-plans
- NIST source index: https://pages.nist.gov/CAD-PMI-Testing/models.html

WSDOT states that each standard-plan drawing is prepared under the direct supervision of a licensed professional engineer. Treat the WSDOT copies as internal research inputs and confirm redistribution or publication permission before releasing a derived public dataset.

The NIST files are benchmark test cases, not confidential production drawings and not examples of preferred GD&T practice. NIST states that the test cases may be used without restriction, requests acknowledgement, and prohibits using the NIST logo in promotional materials. Keep this distinction in any future dataset card.

## Files

- `manifest.tsv`: title, discipline, official URL, source index, and rights note.
- `source_pdfs/`: original downloaded PDFs, unchanged.
- `checksums.sha256`: integrity hashes for the downloaded originals.
- `verification.tsv`: HTTP/file/page checks generated after download.

These source PDFs are not yet camera samples. Print a selected subset at a recorded paper size and scale, then photograph each physical print under the capture matrix defined in the project data-collection protocol. Do not use the nominal PDF sheet size as the physical truth without measuring the printed copy.
