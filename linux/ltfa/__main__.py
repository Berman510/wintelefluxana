"""ltfa: run as `python3 -IB <folder>/ltfa/__main__.py`. -I keeps Python from looking for modules in the current folder."""
import sys
from pathlib import Path

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from ltfa.cli import main
    sys.exit(main())
