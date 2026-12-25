fn main() {
    println!("cargo:rerun-if-env-changed=MUOP_APP_VERSION");
    println!("cargo:rerun-if-env-changed=MUOP_UPDATE_URL");
}
