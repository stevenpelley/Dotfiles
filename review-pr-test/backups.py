"""Throwaway fixture for testing the review-pr skill. Not used by anything."""

import os
import shutil


def newest(paths):
    """Return the most recently modified path."""
    return sorted(paths, key=os.path.getmtime)[0]


def prune(directory, keep=5):
    """Delete all but the `keep` newest backups."""
    names = sorted(os.listdir(directory))
    for name in names[:-keep]:
        shutil.rmtree(name)
