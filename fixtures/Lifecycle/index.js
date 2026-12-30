import 'react-native/setup-env';
import React, {useEffect, useRef, useState} from 'react';
import {AppRegistry, AppState, Pressable, Text, View} from 'react-native';

function Lifecycle() {
  const events = useRef(null);
  const [report, setReport] = useState('Loading');
  useEffect(() => {
    const change = AppState.addEventListener('change', state => {
      if (events.current === null) return;
      events.current.push(state);
      setReport(events.current.join('/'));
    });
    setReport('Ready');
    return () => change.remove();
  }, []);
  function start() {
    events.current = [];
    setReport('Armed');
  }
  return (
    <View style={{flex: 1, backgroundColor: 'white', padding: 24, paddingTop: 112}}>
      <View accessible testID="events" accessibilityLabel={report}>
        <Text>{report}</Text>
      </View>
      <Pressable accessible accessibilityRole="button" testID="start" onPress={start}
        style={{width: 260, height: 56, marginTop: 20}}>
        <Text>Record changes</Text>
      </Pressable>
    </View>
  );
}

AppRegistry.registerComponent('Counter', () => Lifecycle);
