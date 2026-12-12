# SPDX-License-Identifier: Apache-2.0
"""Independent native SDK fixture result checks; no protocol reimplementation."""
import json
import re
from decimal import Decimal

SDK_JOIN = ('FS02D_SDK_JOIN closed=true discover=1 toolPages=4 resourcePages=5 '
            'skillPages=2 resourceReads=7 reads=3 calls=5 echo=3 text=1 fail=1 denied=0')


def require(ok, label):
    if not ok:
        raise RuntimeError(label)


def object_json(raw):
    def pairs(items):
        result = {}
        for key, value in items:
            require(key not in result, 'duplicate JSON key')
            result[key] = value
        return result

    def reject_constant(value):
        raise RuntimeError('invalid JSON constant ' + value)

    value = json.loads(raw.decode('utf-8'), object_pairs_hook=pairs,
                       parse_float=Decimal, parse_constant=reject_constant)
    require(isinstance(value, dict), 'expected JSON object')
    return value


def equal_object(raw, expected):
    actual = object_json(raw)
    require(actual == expected and set(actual) == set(expected), 'SDK echo mismatch')
    for key, value in expected.items():
        require(type(actual[key]) is type(value), 'SDK echo scalar type mismatch')


def tool_error(raw):
    value = object_json(raw)
    require(value.get('resultType') == 'complete' and value.get('isError') is True,
            'SDK tool error envelope')
    content = value.get('content')
    require(isinstance(content, list) and len(content) == 1 and isinstance(content[0], dict)
            and content[0].get('type') == 'text' and content[0].get('text') == 'fixture failure',
            'SDK tool error content')


def verify_join(output):
    lines = output.splitlines()
    sdk = [line for line in lines if line.startswith('FS02D_SDK_JOIN')]
    desc = [line for line in lines if line.startswith('FS02B_DESCRIPTOR_JOIN')]
    require(sdk == [SDK_JOIN], 'SDK joined receipt mismatch')
    require(len(desc) == 1 and re.fullmatch(
        r'FS02B_DESCRIPTOR_JOIN negotiated=true destroyed=(true|false) reads=3 calls=5', desc[0]),
        'descriptor receipt mismatch')
