module.exports = {
  presets: ['module:@react-native/babel-preset'],
  overrides: [{test: /\/CounterPanel\.js$/, plugins: ['react-refresh/babel']}],
};
