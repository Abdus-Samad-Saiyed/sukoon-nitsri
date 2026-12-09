const apiHost = typeof window !== 'undefined' ? window.location.hostname : '127.0.0.1';

export const environment = {
  apiUrl: `http://${apiHost}:8200/api`,
  wsUrl: `ws://${apiHost}:8200/ws`,
  production: false
};
