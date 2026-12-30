//! A protocol peer for races that are hard to schedule in a live UI.
//! The companion reader.py exercises the example against real fixtures.
use appsim::reader::Reader;
use appsim::{Client, Submission, Target};
use std::{fs, os::unix::fs::PermissionsExt, time::Duration};

const TICKET: &str = "abababababababababababababababab";

fn reader(mode: &str) -> Reader {
    let home = tempfile::tempdir().unwrap();
    let executable = home.path().join(mode);
    fs::write(
        &executable,
        r#"#!/usr/bin/env python3
import json, os, sys
mode = os.path.basename(sys.argv[0])
count = 0
for sequence, line in enumerate(sys.stdin, 1):
    q = json.loads(line)
    r = {key:q[key] for key in ('v','id','generation','instance')}
    cmd = q['cmd']
    if cmd == 'hello':
        result = dict(protocol=2, instance=q['instance'], generation=q['generation'],
                      engine='appsim', build='a'*64, version='1', fidelity={},
                      commands=['hello','tree','hit_test','touch'],
                      can_drive=True, supports_tree_containers=True)
    elif cmd in ('tree', 'hit_test'):
        assert q['args']['containers'] is True
        item = dict(role='button', id='increment', label='Increment', frame=[10,10,40,40])
        nodes = [dict(role='container',id='group',frame=[0,0,200,300]), item,
                 dict(role='text',id='count',label=str(count),frame=[60,10,40,40])]
        result = dict(nodes=nodes, sequence=sequence, partial=False,
                      geometry=dict(width=300,height=600,revision=3), revision='%064x'%sequence)
        if mode == 'vanished' and sequence == 3:
            nodes.remove(item)
        if cmd == 'hit_test':
            result['hit'] = dict(kind='exact', index=1)
            if mode == 'grouped':
                result['hit']['kind'] = 'grouped'
            elif mode == 'partial':
                result.update(partial=True, hit=dict(kind='partial'))
            elif mode == 'duplicate':
                nodes[0]['id'] = item['id']
            elif mode == 'replaced':
                item['label'] = 'Remove'
            elif mode == 'moved':
                item['frame'][0] += 5
            elif mode == 'disabled':
                item['disabled'] = True
    elif cmd == 'touch':
        assert q['args'] == dict(x=30, y=30, revision=3)
        r['ticket'] = q['ticket']
        count += 1
        if mode == 'disconnect':
            break
        result = dict(dispatched=True,sequence=sequence)
    else:
        raise AssertionError('unexpected request')
    print(json.dumps(dict(r,ok=result)),flush=True)
"#,
    )
    .unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    let target = Target {
        instance: "1".repeat(32),
        generation: "2".repeat(32),
    };
    let control = Client::new(executable, "3".repeat(64))
        .connect(&target)
        .unwrap();
    Reader::new(control)
}

#[test]
fn only_the_same_exact_target_receives_one_touch() {
    let mut sdk = reader("exact");
    assert_eq!(sdk.focus("count").unwrap().label.as_deref(), Some("0"));
    sdk.focus("increment").unwrap();
    let receipt = sdk.activate(TICKET, Duration::from_secs(2)).unwrap();
    assert!(matches!(receipt, Submission::New(dispatch) if dispatch.dispatched));
    assert_eq!(sdk.focus("count").unwrap().label.as_deref(), Some("1"));
}

#[test]
fn a_vanished_control_cannot_be_replaced_during_a_wait() {
    let mut sdk = reader("vanished");
    sdk.focus("increment").unwrap();
    assert_eq!(
        sdk.activate(TICKET, Duration::from_secs(2)).unwrap_err().0,
        "reader_lost"
    );
    assert_eq!(sdk.read().unwrap_err().0, "reader_no_focus");
    assert_eq!(sdk.focus("count").unwrap().label.as_deref(), Some("0"));
}

#[test]
fn reject_an_unreliable_last_observation_without_touching_anything() {
    for (mode, code) in [
        ("grouped", "reader_changed"),
        ("partial", "reader_partial"),
        ("duplicate", "reader_lost"),
        ("replaced", "reader_changed"),
        ("moved", "reader_changed"),
        ("disabled", "reader_changed"),
    ] {
        let mut sdk = reader(mode);
        sdk.focus("increment").unwrap();
        assert_eq!(
            sdk.activate(TICKET, Duration::from_secs(2)).unwrap_err().0,
            code,
            "{mode}"
        );
        assert_eq!(sdk.focus("count").unwrap().label.as_deref(), Some("0"));
    }
}

#[test]
fn loss_of_the_touch_acknowledgement_preserves_the_unknown_outcome() {
    let mut sdk = reader("disconnect");
    sdk.focus("increment").unwrap();
    assert_eq!(
        sdk.activate(TICKET, Duration::from_secs(2)).unwrap_err().0,
        "outcome_unknown"
    );
}
