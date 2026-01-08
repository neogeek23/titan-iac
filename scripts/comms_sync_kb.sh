#!/usr/bin/env bash
set -euo pipefail

python scripts/knowledge_render_atlas.py --write
python scripts/knowledge_render_atlas.py --write --out services/comms/knowledge
