import axios from 'axios';

const apiClient = axios.create({
  baseURL: '/api',
  headers: { 'Content-Type': 'application/json' },
  withCredentials: true, // send the session cookie on every request
});

apiClient.interceptors.response.use(
  res => res,
  err => {
    // Session expired / not logged in: bounce to login (except while checking session).
    const url: string = err.config?.url || '';
    if (err.response?.status === 401 && !url.includes('/auth/me') && !url.includes('/auth/login')) {
      if (window.location.pathname !== '/login') {
        window.location.assign('/login');
      }
    }
    // A message the server chose to send is worth showing the participant
    // verbatim; an axios transport message ("Network Error") is not. Tagging
    // which is which lets callers show the real reason when there is one and
    // fall back to a connection message when the request never landed.
    const serverMessage: string | undefined = err.response?.data?.error;
    const error = new Error(serverMessage || err.message || 'Request failed');
    (error as Error & { fromServer?: boolean }).fromServer = Boolean(serverMessage);
    return Promise.reject(error);
  },
);

export default apiClient;
