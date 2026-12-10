// Miisiij desktop: the web client is bundled into the app (it is never
// loaded from a server), so a compromised server cannot change the code
// that holds your keys. The server address is entered at first run.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    tauri::Builder::default()
        .run(tauri::generate_context!())
        .expect("Miisiij could not start");
}
