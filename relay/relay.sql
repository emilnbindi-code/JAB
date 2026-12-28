-- JAB bot feed relay
-- Run this once in the SQL editor of a Supabase project. It is safe to run again.
--
-- What it makes: two tables nobody can read directly, and three functions.
--   jab_feed_claim  JAB calls this once to create a feed (it sends hashes of the keys, never the keys)
--   jab_feed_write  the MT5 reporter and the backtest runner post here with the write key
--   jab_feed_read   JAB reads here with the read key
-- Only the newest report per channel is kept, so the tables stay tiny.

create table if not exists public.jab_feeds (
  feed       text primary key check (feed ~ '^[a-z0-9]{8,40}$'),
  whash      text not null,
  rhash      text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.jab_feed_data (
  feed    text not null references public.jab_feeds(feed) on delete cascade,
  channel text not null check (channel in ('mt5', 'backtests')),
  payload jsonb not null,
  at      timestamptz not null default now(),
  primary key (feed, channel)
);

-- Row level security on, with no policies: the API roles can reach the data only through the functions below.
alter table public.jab_feeds enable row level security;
alter table public.jab_feed_data enable row level security;
revoke all on table public.jab_feeds, public.jab_feed_data from public, anon, authenticated;

create or replace function public.jab_hash(t text) returns text
language sql immutable
as $$ select encode(sha256(convert_to(t, 'UTF8')), 'hex') $$;

create or replace function public.jab_feed_claim(p_feed text, p_whash text, p_rhash text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare r public.jab_feeds;
begin
  if p_feed is null or p_feed !~ '^[a-z0-9]{8,40}$'
     or p_whash is null or p_whash !~ '^[0-9a-f]{64}$'
     or p_rhash is null or p_rhash !~ '^[0-9a-f]{64}$' then
    raise exception 'bad feed id or keys';
  end if;
  select * into r from public.jab_feeds where feed = p_feed;
  if found then
    if r.whash = p_whash and r.rhash = p_rhash then
      return jsonb_build_object('ok', true, 'created', false);
    end if;
    raise exception 'that feed id is already taken';
  end if;
  if (select count(*) from public.jab_feeds) >= 200 then
    raise exception 'this relay is full';
  end if;
  insert into public.jab_feeds (feed, whash, rhash) values (p_feed, p_whash, p_rhash);
  return jsonb_build_object('ok', true, 'created', true);
end $$;

create or replace function public.jab_feed_write(p_feed text, p_wkey text, p_channel text, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  if p_wkey is null or not exists (select 1 from public.jab_feeds where feed = p_feed and whash = public.jab_hash(p_wkey)) then
    raise exception 'unknown feed or wrong write key';
  end if;
  if p_channel is null or p_channel not in ('mt5', 'backtests') then
    raise exception 'unknown channel';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'payload must be a JSON object';
  end if;
  if octet_length(p_payload::text) > 400000 then
    raise exception 'payload too large';
  end if;
  insert into public.jab_feed_data (feed, channel, payload, at) values (p_feed, p_channel, p_payload, now())
  on conflict (feed, channel) do update set payload = excluded.payload, at = excluded.at;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.jab_feed_read(p_feed text, p_rkey text) returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  if p_rkey is null or not exists (select 1 from public.jab_feeds where feed = p_feed and rhash = public.jab_hash(p_rkey)) then
    raise exception 'unknown feed or wrong read key';
  end if;
  return coalesce(
    (select jsonb_object_agg(channel, jsonb_build_object('at', at, 'payload', payload))
       from public.jab_feed_data where feed = p_feed),
    '{}'::jsonb);
end $$;

-- The hash helper is internal. The three feed functions are the whole public surface.
revoke all on function public.jab_hash(text) from public, anon, authenticated;
revoke all on function public.jab_feed_claim(text, text, text) from public;
revoke all on function public.jab_feed_write(text, text, text, jsonb) from public;
revoke all on function public.jab_feed_read(text, text) from public;
grant execute on function public.jab_feed_claim(text, text, text) to anon, authenticated;
grant execute on function public.jab_feed_write(text, text, text, jsonb) to anon, authenticated;
grant execute on function public.jab_feed_read(text, text) to anon, authenticated;
