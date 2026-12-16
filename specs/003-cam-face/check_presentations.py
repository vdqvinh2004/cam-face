"""Aggregate labeled Test Recognition trials. No camera, images, logs, or credentials."""
import csv
import io
import sys
from collections import Counter, defaultdict

HEADER = ['split', 'person', 'display', 'light', 'kind', 'outcome']


def evaluate(source):
    rows = csv.reader(source)
    if next(rows, []) != HEADER:
        raise ValueError('expected header: ' + ','.join(HEADER))
    groups = defaultdict(Counter)
    seen = {}
    for number, row in enumerate(rows, 2):
        if len(row) != len(HEADER):
            raise ValueError(f'invalid column count at row {number}')
        split, person, display, light, kind, outcome = row
        if (split not in ('tune', 'test') or not person or not display or not light
                or kind not in ('owner', 'stranger', 'photo', 'video')
                or outcome not in ('match', 'nomatch', 'unavailable')
                or (kind == 'video' and display == '-')):
            raise ValueError(f'invalid trial at row {number}')
        for key in [('person', person), ('display', display)]:
            if key[1] != '-' and seen.setdefault(key, split) != split:
                raise ValueError(f'{key[0]} appears in both splits at row {number}')
        if split == 'test':
            groups[kind][outcome] += 1
    if not groups:
        raise ValueError('no held-out trials')
    return groups


def report(groups):
    for kind in ('owner', 'stranger', 'photo', 'video'):
        counts = groups[kind]
        total = sum(counts.values())
        if not total:
            print(f'{kind}: not measured')
            continue
        errors = total - counts['match'] if kind == 'owner' else counts['match']
        metric = 'not_accepted' if kind == 'owner' else 'accepted'
        print(f'{kind}: {metric}={errors}/{total} ({errors/total:.2%}) unavailable={counts["unavailable"]}')


def self_test():
    header = ','.join(HEADER) + '\n'
    trials = header + 'tune,a,x,day,video,match\ntest,b,y,day,video,nomatch\ntest,b,-,dim,owner,unavailable\n'
    assert evaluate(io.StringIO(trials)) == {'video': {'nomatch': 1}, 'owner': {'unavailable': 1}}
    for invalid in ('test,a,z,day,photo,match', 'test,b,x,dim,video,match', 'test,b,-,day,video,unknown'):
        try:
            evaluate(io.StringIO(trials + invalid))
        except ValueError:
            continue
        raise AssertionError('invalid or overlapping trial accepted')
    print('Presentation metrics: synthetic counts and split checks passed; no real presentations tested.')


if __name__ == '__main__':
    if sys.argv[1:] == ['--self-test']:
        self_test()
    elif len(sys.argv) == 2:
        with open(sys.argv[1], newline='', encoding='utf-8') as file:
            report(evaluate(file))
    else:
        sys.exit('usage: check_presentations.py TRIALS.csv | --self-test')
