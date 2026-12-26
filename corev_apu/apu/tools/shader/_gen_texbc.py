#!/usr/bin/env python3
# Regenerate ONLY the tex_bc vector set through the canonical
# shader_vectors.main() pipeline (base/mut/bad/opt arms + lavapipe
# oracle fold) by narrowing DESC to the single entry.  main() has no
# per-name filter; this is the supported one-off path.
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv

sv.DESC = {'tex_bc': sv.DESC['tex_bc']}
sys.exit(sv.main())
