import 'react-native/setup-env';
import React, {useState} from 'react';
import {AppRegistry, Pressable, Text, TextInput, View} from 'react-native';

function Counter() {
  const [count, setCount] = useState(0);
  const increment = () => setCount(n => n + 1);
  const button = (id, label, action, disabled = false) => (
    <Pressable accessible accessibilityRole="button" testID={id} disabled={disabled}
      accessibilityState={{disabled}} onPress={action} style={{width: 260, height: 48}}>
      <Text>{label}</Text>
    </Pressable>
  );
  return (
    <View style={{flex: 1, backgroundColor: 'white', padding: 32, paddingTop: 96}}>
      <View accessible testID="marker" accessibilityLabel="Marker"
        style={{width: 64, height: 64, backgroundColor: ['red', 'lime', 'blue'][Math.min(count, 2)]}} />
      <View accessible testID="count" accessibilityLabel={String(count)}>
        <Text>{count}</Text>
      </View>
      {button('increment', 'Increment', increment)}
      {button('inert', 'No effect', () => {})}
      {button('disabled', 'Disabled', increment, true)}
      <TextInput secureTextEntry testID="password" value="fixture-password" style={{height: 48}} />
      <View>
        {button('covered', 'Covered', increment)}
        <View onStartShouldSetResponder={() => true}
          style={{position: 'absolute', inset: 0, backgroundColor: 'lightgray'}} />
      </View>
    </View>
  );
}
AppRegistry.registerComponent('Counter', () => Counter);
