// ---- Homeo Guru — Supabase connection (public values only) ----
window.HOMOEO_CONFIG = {
  supabaseUrl: "https://zndqaxzjshifhhbhpnpy.supabase.co",
  supabaseAnonKey: "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InpuZHFheHpqc2hpZmhoYmhwbnB5Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTcwNjgwMjIsImV4cCI6MjExMjY0NDAyMn0.My05vLK2ZoacG77MSe5fvXl98kLiOc5MWPZEaurN5oc",
  // Address of the doctor app, sent to customers. Worked out from wherever the site is hosted.
  appUrl: location.origin + "/app/",
  // Do not change unless you also change DOMAIN in supabase/functions/homeo-manage-user/index.ts
  loginDomain: "users.homoeo.app"
};
