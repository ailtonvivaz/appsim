import React, {useState} from 'react';
import {Pressable, Text, View} from 'react-native';

const message = 'Before edit';

// Only export the component so React can preserve its hooks across edits.
export default function CounterPanel({loaded}) {
  const [count, setCount] = useState(0);
  return (
    <View>
      <View accessible testID="message" accessibilityLabel={message}>
        <Text>{message}</Text>
      </View>
      <Pressable accessible accessibilityRole="button" testID="emit"
        accessibilityLabel={`Emit ${count}`} style={{height: 48}}
        onPress={() => {
          console.log('metro-fixture', loaded);
          setCount(n => n + 1);
        }}>
        <Text>Emit {count}</Text>
      </Pressable>
    </View>
  );
}
