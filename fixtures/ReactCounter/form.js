import 'react-native/setup-env';
import React, {useRef, useState} from 'react';
import {AppRegistry, InputAccessoryView, Pressable, StyleSheet, Text, TextInput, View} from 'react-native';
import options from './form-options.json';

const initialCode = '68';
const accessoryID = 'code-toolbar';
const barColor = '#175C69';

function Readout({id, value}) {
  return (
    <View accessible testID={id} accessibilityLabel={value}>
      <Text style={styles.readout}>{value}</Text>
    </View>
  );
}

function Form() {
  // Only native maxLength limits these uncontrolled fields. Observe exactly
  // what the app receives, keeping only the length of the private input.
  const [length, setLength] = useState(initialCode.length);
  const [amount, setAmount] = useState('');
  const [notes, setNotes] = useState('');
  const code = useRef(null);
  const [doneCount, setDoneCount] = useState(0);
  const [submitCount, setSubmitCount] = useState(0);
  // The decimal field uses the native toolbar created by React Native.
  const amountActions = options.accessory ? {
    returnKeyType: 'done',
    inputAccessoryViewButtonLabel: 'Confirm',
    submitBehavior: 'blurAndSubmit',
    onSubmitEditing: () => setSubmitCount(count => count + 1),
  } : {};
  function finishCode() {
    setDoneCount(count => count + 1);
    code.current?.blur();
  }
  return (
    <View style={styles.page}>
      <TextInput ref={code} testID="code" accessibilityLabel="Private code" placeholder="Private code"
        inputAccessoryViewID={options.accessory ? accessoryID : undefined}
        keyboardType="number-pad" secureTextEntry defaultValue={initialCode} maxLength={4}
        onChangeText={text => setLength(text.length)} style={styles.field} />
      <Readout id="code-length" value={String(length)} />
      <TextInput {...amountActions} testID="amount" accessibilityLabel="Amount" placeholder="Amount"
        keyboardType="decimal-pad" maxLength={4} onChangeText={setAmount} style={styles.field} />
      <Readout id="amount-result" value={amount || 'Empty'} />
      <TextInput testID="notes" accessibilityLabel="Notes" placeholder="Notes" multiline
        maxLength={6} autoCorrect={false} autoCapitalize="none" onChangeText={setNotes}
        style={[styles.field, {height: 76}]} />
      <Readout id="notes-result" value={notes.replace(/\n/g, '↵') || 'Empty'} />
      {options.accessory && (
        <View style={styles.callbacks}>
          <Readout id="done-count" value={`Done ${doneCount}`} />
          <Readout id="submit-count" value={`Submitted ${submitCount}`} />
        </View>
      )}
      {options.accessory && (
        <InputAccessoryView nativeID={accessoryID} backgroundColor={barColor} style={{height: 44}}>
          <View style={styles.toolbar}>
            <Pressable testID="code-done" accessible accessibilityRole="button"
              accessibilityLabel="Done" onPress={finishCode} style={styles.done}>
              <Text style={styles.doneText}>Done</Text>
            </Pressable>
          </View>
        </InputAccessoryView>
      )}
    </View>
  );
}

const styles = StyleSheet.create({
  page: {flex: 1, padding: 28, paddingTop: 94, backgroundColor: 'white'},
  field: {height: 48, padding: 10, borderWidth: 1, borderRadius: 8,
    borderColor: '#8995a1', color: '#15212c', fontSize: 17},
  readout: {color: '#33485b', fontSize: 16, marginVertical: 10},
  callbacks: {flexDirection: 'row', justifyContent: 'space-between'},
  toolbar: {height: 44, backgroundColor: barColor, flexDirection: 'row', justifyContent: 'flex-end'},
  done: {width: 88, height: 44, alignItems: 'center', justifyContent: 'center'},
  doneText: {color: 'white', fontWeight: '600', fontSize: 17},
});

// The prebuilt app delegate starts this module by name.
AppRegistry.registerComponent('Counter', () => Form);
