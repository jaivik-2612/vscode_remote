# Components named in the manifest (activities, receivers, the provider and
# the services) are kept by the rules AAPT2 generates.

# BindGrant (UI5) is started by name by the module, as root, through
# app_process: nothing in the app calls it, so it is kept here.
-keep class org.antumbra.welcome.BindGrant {
    public static void main(java.lang.String[]);
}
