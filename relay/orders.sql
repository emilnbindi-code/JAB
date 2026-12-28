-- JAB order entry: open a trade from the Bots page
-- Run this once in the SQL editor of the Supabase project, after control.sql. It is safe to run again.
--
-- Off for every feed until its owner switches it on in JAB and saves limits. One more command then exists:
--   open      buy or sell one market at the market price, with a stop, sized from the money at risk
--
-- The limits are set in JAB and kept here, on the feed:
--   maxRisk    the most money one order may risk
--   maxLots    the largest size the reporter may place (0 = no cap)
--   maxOpen    no new order while this many trades are already open
--   maxPerDay  orders per day (UTC)
--   symbols    the markets an order may name
-- The relay refuses an order that breaks maxRisk, maxPerDay or symbols, or that has no stop. It hands maxLots and
-- maxOpen to the reporter with the order, because only MT5 knows the size and what is open.
--
-- Who can do what:
--   jab_open_set   switch order entry on (with limits) or off (null). Needs BOTH the read key and the write key,
--                  and trade controls must already be on.
--   jab_cmd_open   JAB sends an order. Needs the control key.
-- Like every command, an order that the reporter does not collect within 90 seconds is thrown away.

alter table public.jab_feeds add column if not exists open_limits jsonb;
alter table public.jab_commands add column if not exists args jsonb;
alter table public.jab_commands drop constraint if exists jab_commands_kind_check;
alter table public.jab_commands add constraint jab_commands_kind_check check (kind in ('close', 'flatten', 'resume', 'open'));

create or replace function public.jab_open_set(p_feed text, p_rkey text, p_wkey text, p_limits jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  lim       jsonb;
  max_risk  numeric;
  max_lots  numeric;
  max_open  int;
  max_day   int;
  syms      jsonb;
begin
  if p_rkey is null or p_wkey is null or not exists (
       select 1 from public.jab_feeds
       where feed = p_feed and rhash = public.jab_hash(p_rkey) and whash = public.jab_hash(p_wkey)) then
    raise exception 'unknown feed or wrong keys';
  end if;
  if p_limits is null or jsonb_typeof(p_limits) = 'null' then
    update public.jab_feeds set open_limits = null where feed = p_feed;
    delete from public.jab_commands where feed = p_feed and kind = 'open' and taken_at is null;
    return jsonb_build_object('ok', true, 'on', false);
  end if;
  if not exists (select 1 from public.jab_feeds where feed = p_feed and chash is not null) then
    raise exception 'turn on trade controls first';
  end if;
  begin
    max_risk := (p_limits->>'maxRisk')::numeric;
    max_lots := coalesce((p_limits->>'maxLots')::numeric, 0);
    max_open := (p_limits->>'maxOpen')::int;
    max_day  := (p_limits->>'maxPerDay')::int;
    syms     := p_limits->'symbols';
  exception when others then
    raise exception 'those limits are not valid';
  end;
  if max_risk is null or max_risk <= 0 or max_risk > 1000000
     or max_lots < 0 or max_lots > 10000
     or max_open is null or max_open < 1 or max_open > 100
     or max_day is null or max_day < 1 or max_day > 200
     or syms is null or jsonb_typeof(syms) <> 'array' or jsonb_array_length(syms) < 1 or jsonb_array_length(syms) > 40
     or exists (select 1 from jsonb_array_elements(syms) e where jsonb_typeof(e) <> 'string' or (e #>> '{}') !~ '^[A-Za-z0-9._#+-]{1,32}$') then
    raise exception 'those limits are not valid';
  end if;
  lim := jsonb_build_object('maxRisk', max_risk, 'maxLots', max_lots, 'maxOpen', max_open, 'maxPerDay', max_day, 'symbols', syms);
  update public.jab_feeds set open_limits = lim where feed = p_feed;
  return jsonb_build_object('ok', true, 'on', true, 'limits', lim);
end $$;

create or replace function public.jab_cmd_open(p_feed text, p_ckey text, p_symbol text, p_side text, p_risk numeric, p_sl numeric, p_tp numeric) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  lim    jsonb;
  new_id bigint;
begin
  if p_ckey is null or not exists (
       select 1 from public.jab_feeds where feed = p_feed and chash is not null and chash = public.jab_hash(p_ckey)) then
    raise exception 'trade controls are off for this feed, or the control key is wrong';
  end if;
  select open_limits into lim from public.jab_feeds where feed = p_feed;
  if lim is null then
    raise exception 'order entry is off for this feed';
  end if;
  if p_side is null or p_side not in ('buy', 'sell') then
    raise exception 'an order has to be a buy or a sell';
  end if;
  if p_symbol is null or not (lim->'symbols') ? p_symbol then
    raise exception 'that market is not on your allowed list';
  end if;
  if p_risk is null or p_risk <= 0 then
    raise exception 'the money at risk has to be more than zero';
  end if;
  if p_risk > (lim->>'maxRisk')::numeric then
    raise exception 'that risks more than your limit of % a trade', (lim->>'maxRisk');
  end if;
  if p_sl is null or p_sl <= 0 then
    raise exception 'every order needs a stop';
  end if;
  if p_tp is not null and p_tp < 0 then
    raise exception 'that target is not a price';
  end if;
  if (select count(*) from public.jab_commands where feed = p_feed and kind = 'open' and created_at >= date_trunc('day', now()))
     >= (lim->>'maxPerDay')::int then
    raise exception 'you have reached your limit of % orders today', (lim->>'maxPerDay');
  end if;
  if (select count(*) from public.jab_commands where feed = p_feed and created_at > now() - interval '10 minutes') >= 40 then
    raise exception 'too many commands in the last ten minutes';
  end if;
  insert into public.jab_commands (feed, kind, ticket, args)
  values (p_feed, 'open', 0, jsonb_build_object('symbol', p_symbol, 'side', p_side, 'risk', p_risk, 'sl', p_sl,
          'tp', coalesce(p_tp, 0), 'maxLots', (lim->>'maxLots')::numeric, 'maxOpen', (lim->>'maxOpen')::int))
  returning id into new_id;
  return jsonb_build_object('ok', true, 'id', new_id);
end $$;

-- Switching trade controls off also switches order entry off.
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
    update public.jab_feeds set open_limits = null where feed = p_feed;
    delete from public.jab_commands where feed = p_feed and taken_at is null;
  end if;
  return jsonb_build_object('ok', true, 'on', p_chash is not null and p_chash <> '');
end $$;

-- The reporter's line for an order carries its details and the two limits only MT5 can apply:
--   id|open|0|symbol|side|risk|stop|target|maxLots|maxOpen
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
    returning id, kind, ticket, args)
  select coalesce(string_agg(
           id || '|' || kind || '|' || ticket ||
           case when kind = 'open' then
             '|' || (args->>'symbol') || '|' || (args->>'side') || '|' || (args->>'risk') || '|' || (args->>'sl') ||
             '|' || (args->>'tp') || '|' || (args->>'maxLots') || '|' || (args->>'maxOpen')
           else '' end, ';' order by id), '') into out_text from picked;
  return out_text;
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
    select jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'ticket', ticket, 'at', created_at, 'ok', ok, 'note', note, 'args', args,
             'state', case when done_at is not null then 'done'
                           when taken_at is not null then 'taken'
                           when created_at < now() - interval '90 seconds' then 'expired'
                           else 'waiting' end) order by id desc)
    from (select * from public.jab_commands where feed = p_feed order by id desc limit 12) c), '[]'::jsonb);
end $$;

revoke all on function public.jab_open_set(text, text, text, jsonb) from public;
revoke all on function public.jab_cmd_open(text, text, text, text, numeric, numeric, numeric) from public;
grant execute on function public.jab_open_set(text, text, text, jsonb) to anon, authenticated;
grant execute on function public.jab_cmd_open(text, text, text, text, numeric, numeric, numeric) to anon, authenticated;
