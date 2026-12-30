import 'react-native/setup-env';
import React from 'react';
import {AppRegistry, Text, View} from 'react-native';
import CounterPanel from './CounterPanel';

// A full reload must re-evaluate the module and reset component state.
const loaded = String(Date.now());

function Metro() {
  return (
    <View style={{flex: 1, padding: 32, paddingTop: 96, backgroundColor: 'white'}}>
      <View accessible testID="mode" accessibilityLabel={__DEV__ ? 'Development' : 'Production'}>
        <Text>{__DEV__ ? 'Development' : 'Production'}</Text>
      </View>
      <View accessible testID="loaded" accessibilityLabel={loaded}>
        <Text>{loaded}</Text>
      </View>
      <CounterPanel loaded={loaded} />
    </View>
  );
}

AppRegistry.registerComponent('Metro', () => Metro);
