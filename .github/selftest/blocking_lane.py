"""Write the Zavet and React Doctor steps of a pr-checks lane as a local action.

A called workflow that fails turns its caller red, so Self test cannot run
pr-checks.yml with a blocking check that fails. It can run the lane's own steps in
a composite action on `continue-on-error` and read the outcome. Every step that
decides the verdict is copied as it stands in pr-checks.yml, and the runner itself
evaluates it. Only these differ:

- the two actions are one stand-in that always fails, called without inputs
- their `if:` drops the matrix and the earlier steps, which do not exist here
- a composite's inputs are strings, so `inputs.x-blocking` is compared with 'true'

Usage: blocking_lane.py DIR (inside the checkout; DIR is the action to call).
"""
import json
import os
import re
import sys

from lib import load

CHECKS = ('zavet', 'react-doctor')
BLOCKING = re.compile(r'inputs\.((?:%s)-blocking)' % '|'.join(CHECKS))


def typed(value):
    """A step's value with each blocking input read as the boolean the workflow has."""
    if isinstance(value, dict):
        return {k: typed(v) for k, v in value.items()}
    return BLOCKING.sub(r"(inputs.\1 == 'true')", value) if isinstance(value, str) else value


def write(path, action):
    os.makedirs(path)
    with open(os.path.join(path, 'action.yml'), 'w') as f:
        json.dump(action, f, indent=2)   # JSON is YAML


out = os.path.relpath(sys.argv[1])
steps = []
for step in load('.github/workflows/pr-checks.yml')['jobs']['lanes']['steps']:
    if step.get('id') in CHECKS:
        steps.append({'id': step['id'], 'name': step['name'], 'if': '!cancelled()', 'uses': './%s/fails' % out,
                      'continue-on-error': typed(step.get('continue-on-error', False))})
    elif BLOCKING.search(str(step.get('if', ''))):
        steps.append(typed(step))

write(out, {
    'name': 'The blocking steps of a lane', 'description': 'Written by blocking_lane.py',
    'inputs': {c + '-blocking': {'description': 'As in pr-checks.yml', 'default': 'false'} for c in CHECKS},
    'runs': {'using': 'composite', 'steps': steps},
})
write(os.path.join(out, 'fails'), {
    'name': 'A check that fails', 'description': 'Written by blocking_lane.py',
    'runs': {'using': 'composite', 'steps': [{'shell': 'bash', 'run': 'exit 1'}]},
})
print('%s: %s' % (out, ', '.join(s.get('id') or s['name'] for s in steps)))
