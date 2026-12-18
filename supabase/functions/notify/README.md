Edge Function `notify` (deployed to project ivmsvsycqphamlpnrecq, verify_jwt off; authenticated by the
x-notify-secret header from private.settings). Source as deployed: see the Supabase dashboard > Edge Functions > notify.
Uses npm:web-push@3.6.7 and the service role key to read the notification and the person's push subscriptions,
removes subscriptions the push service reports as gone (404/410).
