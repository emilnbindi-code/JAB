-- JAB trade controls: close a trade, or close everything and pause, from the Bots page
-- Run this once in the SQL editor of the Supabase project, after relay.sql. It is safe to run again.
--
-- How it works: JAB puts a short command on the relay. The reporter in MT5 collects it within a few seconds,
-- carries it out, and writes back what happened. The only commands that exist are:
--   close     close one open trade, by its ticket
--   flatten   close every open trade, delete every pending order, and pause the bots
--   resume    lift the pause
-- These three cannot open a trade or change a stop or target. Opening is a separate switch with its own file,
-- orders.sql; until that is run and switched on, the relay refuses anything else.
--
-- Who can do what:
--   jab_control_set   switch controls on or off for a feed. Needs BOTH the read key and the write key, which only the
--                     JAB profile that made the feed holds. It stores the hash of a third key, the control key.
--   jab_cmd_send      JAB sends a command. Needs the control key.
--   jab_cmd_list      JAB reads back the last few commands and how they went. Needs the control key.
--   jab_cmd_take      the reporter collects waiting commands. Needs the write key. A command older than 90 seconds
--                     is never handed over, so a stale tap cannot fire later.
--   jab_cmd_done      the reporter records the outcome. Needs the write key.

alter table public.jab_feeds add column if not exists chash text;

create table if not exists public.jab_commands (
  id         bigserial primary key,
  feed       text not null references public.jab_feeds(feed) on delete cascade,
  kind       text not null check (kind in ('close', 'flatten', 'resume')),
  ticket     bigint not null default 0,
  created_at timestamptz not null default now(),
  taken_at   timestamptz,
  done_at    timestamptz,
  ok         boolean,
  note       text
);
create index if not exists jab_commands_feed_idx on public.jab_commands (feed, id desc);

alter table public.jab_commands enable row level security;
revoke all on table public.jab_commands from public, anon, authenticated;
revoke all on sequence public.jab_commands_id_seq from public, anon, authenticated;

create or replace function public.jab_control_set(p_feed text, p_rkey text, p_wkey text, p_chash text) returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  if p_rkey is null or p_wkey is null or not exists (
       select 1 from public.jab_feeds
       where feed = p_feed and rhash = public.jab_hash(p_rkey) and whash = public.jab_hash(p_wkey)) then
    raise exception 'unknown feed or wrong keys';
  end if;
  if p_chash is not null and p_chash <> '' and p_chash !~ '^[0-9a-f]{64}$' then
    raise exception 'bad control key';
  end if;
  update public.jab_feeds set chash = nullif(p_chash, '') where feed = p_feed;
  if p_chash is null or p_chash = '' then
    delete from public.jab_commands where feed = p_feed and taken_at is null;   -- nothing left waiting once switched off
  end if;
  return jsonb_build_object('ok', true, 'on', p_chash is not null and p_chash <> '');
end $$;

create or replace function public.jab_cmd_send(p_feed text, p_ckey text, p_kind text, p_ticket bigint) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare new_id bigint;
begin
  if p_ckey is null or not exists (
       select 1 from public.jab_feeds where feed = p_feed and chash is not null and chash = public.jab_hash(p_ckey)) then
    raise exception 'trade controls are off for this feed, or the control key is wrong';
  end if;
  if p_kind is null or p_kind not in ('close', 'flatten', 'resume') then
    raise exception 'unknown command';
  end if;
  if p_kind = 'close' and (p_ticket is null or p_ticket <= 0) then
    raise exception 'a close needs the ticket of the trade';
  end if;
  if (select count(*) from public.jab_commands where feed = p_feed and created_at > now() - interval '10 minutes') >= 40 then
    raise exception 'too many commands in the last ten minutes';
  end if;
  insert into public.jab_commands (feed, kind, ticket)
  values (p_feed, p_kind, case when p_kind = 'close' then p_ticket else 0 end)
  returning id into new_id;
  delete from public.jab_commands where feed = p_feed and created_at < now() - interval '7 days';
  return jsonb_build_object('ok', true, 'id', new_id);
end $$;

create or replace function public.jab_cmd_list(p_feed text, p_ckey text) returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  if p_ckey is null or not exists (
       select 1 from public.jab_feeds where feed = p_feed and chash is not null and chash = public.jab_hash(p_ckey)) then
    raise exception 'trade controls are off for this feed, or the control key is wrong';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'ticket', ticket, 'at', created_at, 'ok', ok, 'note', note,
             'state', case when done_at is not null then 'done'
                           when taken_at is not null then 'taken'
                           when created_at < now() - interval '90 seconds' then 'expired'
                           else 'waiting' end) order by id desc)
    from (select * from public.jab_commands where feed = p_feed order by id desc limit 12) c), '[]'::jsonb);
end $$;

-- Returns plain text so the reporter needs no JSON reader: "id|kind|ticket;id|kind|ticket", or "" when there is nothing.
-- A leading "!" means controls are switched off on the relay, so the reporter can say so.
create or replace function public.jab_cmd_take(p_feed text, p_wkey text) returns text
language plpgsql security definer set search_path = public
as $$
declare out_text text;
begin
  if p_wkey is null or not exists (select 1 from public.jab_feeds where feed = p_feed and whash = public.jab_hash(p_wkey)) then
    raise exception 'unknown feed or wrong write key';
  end if;
  if not exists (select 1 from public.jab_feeds where feed = p_feed and chash is not null) then
    return '!off';
  end if;
  with picked as (
    update public.jab_commands set taken_at = now()
    where feed = p_feed and taken_at is null and created_at > now() - interval '90 seconds'
    returning id, kind, ticket)
  select coalesce(string_agg(id || '|' || kind || '|' || ticket, ';' order by id), '') into out_text from picked;
  return out_text;
end $$;

create or replace function public.jab_cmd_done(p_feed text, p_wkey text, p_id bigint, p_ok boolean, p_note text) returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  if p_wkey is null or not exists (select 1 from public.jab_feeds where feed = p_feed and whash = public.jab_hash(p_wkey)) then
    raise exception 'unknown feed or wrong write key';
  end if;
  update public.jab_commands set done_at = now(), ok = coalesce(p_ok, false), note = left(coalesce(p_note, ''), 300)
  where id = p_id and feed = p_feed and taken_at is not null and done_at is null;
  return jsonb_build_object('ok', found);
end $$;

revoke all on function public.jab_control_set(text, text, text, text) from public;
revoke all on function public.jab_cmd_send(text, text, text, bigint) from public;
revoke all on function public.jab_cmd_list(text, text) from public;
revoke all on function public.jab_cmd_take(text, text) from public;
revoke all on function public.jab_cmd_done(text, text, bigint, boolean, text) from public;
grant execute on function public.jab_control_set(text, text, text, text) to anon, authenticated;
grant execute on function public.jab_cmd_send(text, text, text, bigint) to anon, authenticated;
grant execute on function public.jab_cmd_list(text, text) to anon, authenticated;
grant execute on function public.jab_cmd_take(text, text) to anon, authenticated;
grant execute on function public.jab_cmd_done(text, text, bigint, boolean, text) to anon, authenticated;
