-- =====================================================================
-- 追加アップデート：抽選モード（会場iPadのみ／誰でも／抽選コード）
-- Supabase の「SQL Editor」に丸ごと貼り付けて Run してください。
-- 何度実行しても大丈夫です。在庫・セット・パスコードはそのまま残ります。
-- =====================================================================

-- 抽選モード：staff = パスコードを入れた端末のみ / open = 誰でも / code = 抽選コードを持っている人
alter table kuji_state add column if not exists draw_mode text not null default 'staff';
do $$ begin
  alter table kuji_state add constraint kuji_state_mode check (draw_mode in ('staff','open','code'));
exception when duplicate_object then null; end $$;
update kuji_state set draw_mode = 'open' where draw_mode = 'staff' and draw_requires_pass = false;

-- 抽選コード（中身は誰にも直接は読ませない）
create table if not exists kuji_codes (
  code       text primary key,
  uses_left  int  not null check (uses_left >= 0),
  uses_total int  not null,
  created_at timestamptz not null default now(),
  used_at    timestamptz
);
alter table kuji_codes enable row level security;

-- 抽選（モードに応じてチェック）
drop function if exists kuji_draw(int, text);
create or replace function kuji_draw(n int, pass text default null, p_code text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  sid uuid; mode text; lim int; total int; r int; p record; i int; left_ int; c text; use_code boolean := false;
  out jsonb := '[]'::jsonb;
begin
  if n is null or n < 1 or n > 99 then raise exception 'bad n'; end if;
  select active_set, draw_mode, max_draw into sid, mode, lim from kuji_state where id = 1 for update;
  n := least(n, coalesce(lim, 99));   -- 1回の上限
  if not _kuji_ok(pass) then
    if mode = 'staff' then raise exception 'bad pass'; end if;
    if mode = 'code' then
      c := upper(regexp_replace(coalesce(p_code,''), '[^A-Za-z0-9]', '', 'g'));
      select uses_left into left_ from kuji_codes where code = c for update;
      if left_ is null then raise exception 'bad code'; end if;
      if left_ = 0 then raise exception 'used code'; end if;
      n := least(n, left_);
      use_code := true;
    end if;
  end if;
  if sid is null then raise exception 'no active set'; end if;
  perform 1 from kuji_prizes where set_id = sid for update;
  for i in 1..n loop
    select coalesce(sum(stock),0) into total from kuji_prizes where set_id = sid and stock > 0;
    exit when total = 0;
    r := floor(random() * total)::int;
    for p in select * from kuji_prizes where set_id = sid and stock > 0 order by idx, id loop
      if r < p.stock then
        update kuji_prizes set stock = stock - 1 where id = p.id;
        out := out || jsonb_build_array(jsonb_build_object('rank', p.rank, 'name', p.name, 'color', p.color));
        exit;
      end if;
      r := r - p.stock;
    end loop;
  end loop;
  if jsonb_array_length(out) > 0 then
    insert into kuji_draws(set_id, items) values (sid, out);
    if use_code then
      update kuji_codes set uses_left = uses_left - jsonb_array_length(out), used_at = now() where code = c;
    end if;
  end if;
  return out;
end $$;

-- お客さん用：コードの残り回数を確認（null = 存在しない）
create or replace function kuji_code_info(p_code text) returns int
language sql security definer set search_path = public, extensions stable as $$
  select uses_left from kuji_codes where code = upper(regexp_replace(coalesce(p_code,''), '[^A-Za-z0-9]', '', 'g'));
$$;

-- 管理：モード変更
create or replace function kuji_set_draw_mode(pass text, mode text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _kuji_need(pass);
  if mode not in ('staff','open','code') then raise exception 'bad mode'; end if;
  update kuji_state set draw_mode = mode, draw_requires_pass = (mode <> 'open') where id = 1;
end $$;

-- 管理：コードをまとめて発行（紛らわしい 0/O/1/I を除いた6文字）
create or replace function kuji_make_codes(pass text, cnt int, uses int) returns setof text
language plpgsql security definer set search_path = public, extensions as $$
declare alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; c text; made int := 0; k int;
begin
  perform _kuji_need(pass);
  if cnt < 1 or cnt > 500 or uses < 1 or uses > 99 then raise exception 'bad count'; end if;
  while made < cnt loop
    c := '';
    for k in 1..6 loop c := c || substr(alphabet, 1 + floor(random() * 32)::int, 1); end loop;
    begin
      insert into kuji_codes(code, uses_left, uses_total) values (c, uses, uses);
      made := made + 1;
      return next c;
    exception when unique_violation then null;
    end;
  end loop;
end $$;

create or replace function kuji_list_codes(pass text)
returns table(code text, uses_left int, uses_total int, created_at timestamptz, used_at timestamptz)
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _kuji_need(pass);
  return query select k.code, k.uses_left, k.uses_total, k.created_at, k.used_at from kuji_codes k order by k.created_at desc, k.code;
end $$;

-- 管理：コード削除（only_used = true なら使い切ったものだけ）
create or replace function kuji_delete_codes(pass text, only_used boolean) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare d int;
begin
  perform _kuji_need(pass);
  delete from kuji_codes where (not only_used) or uses_left = 0;
  get diagnostics d = row_count;
  return d;
end $$;

grant execute on function kuji_draw(int, text, text), kuji_code_info(text), kuji_set_draw_mode(text, text),
  kuji_make_codes(text, int, int), kuji_list_codes(text), kuji_delete_codes(text, boolean) to anon, authenticated;

-- ---------- 表示設定：お客さん（パスコード未入力の端末）に履歴・残り本数を見せるか ----------
alter table kuji_state add column if not exists show_history boolean not null default true;
alter table kuji_state add column if not exists show_stock   boolean not null default true;

create or replace function kuji_set_display(pass text, p_history boolean, p_stock boolean) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _kuji_need(pass);
  update kuji_state set show_history = p_history, show_stock = p_stock where id = 1;
end $$;
grant execute on function kuji_set_display(text, boolean, boolean) to anon, authenticated;

-- ---------- 1回にまとめて引ける上限（1〜99） ----------
alter table kuji_state add column if not exists max_draw int not null default 99;
do $$ begin
  alter table kuji_state add constraint kuji_state_max_draw check (max_draw between 1 and 99);
exception when duplicate_object then null; end $$;

create or replace function kuji_set_max_draw(pass text, p_max int) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _kuji_need(pass);
  if p_max is null or p_max < 1 or p_max > 99 then raise exception 'bad max'; end if;
  update kuji_state set max_draw = p_max where id = 1;
end $$;
grant execute on function kuji_set_max_draw(text, int) to anon, authenticated;

-- ---------- 賞品ごとの残り本数表示（全体の表示がオフでも、選んだ賞品だけ見せる） ----------
alter table kuji_prizes add column if not exists show_stock boolean not null default false;
alter table kuji_prizes add column if not exists cutin boolean not null default false;

-- 表示だけを切り替える（在庫には触らない）
create or replace function kuji_set_prize_display(pass text, p_id bigint, p_show boolean) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _kuji_need(pass);
  update kuji_prizes set show_stock = coalesce(p_show, false) where id = p_id;
  if not found then raise exception 'no prize'; end if;
end $$;
grant execute on function kuji_set_prize_display(text, bigint, boolean) to anon, authenticated;

-- セット保存時に賞品ごとの表示設定も引き継ぐ
create or replace function kuji_save_set(pass text, sid uuid, p_name text, p_title text, p_sub text, p_prizes jsonb)
returns uuid language plpgsql security definer set search_path = public, extensions as $$
declare e jsonb; i int := 0;
begin
  perform _kuji_need(pass);
  if sid is null then
    insert into kuji_sets(name, title, sub) values (p_name, p_title, p_sub) returning id into sid;
  else
    update kuji_sets set name = p_name, title = p_title, sub = p_sub where id = sid;
    if not found then raise exception 'no set'; end if;
    delete from kuji_prizes where set_id = sid;
  end if;
  for e in select * from jsonb_array_elements(coalesce(p_prizes, '[]'::jsonb)) loop
    insert into kuji_prizes(set_id, idx, rank, name, color, stock, initial, show_stock, cutin)
    values (sid, i, coalesce(e->>'rank',''), coalesce(e->>'name',''), coalesce(e->>'color','#5fe01c'),
            greatest(0, coalesce((e->>'stock')::int, 0)), greatest(0, coalesce((e->>'initial')::int, 0)),
            coalesce((e->>'show_stock')::boolean, false), coalesce((e->>'cutin')::boolean, false));
    i := i + 1;
  end loop;
  return sid;
end $$;

-- ---------- カットイン（選んだ賞で写真を出す） ----------
alter table kuji_state add column if not exists cutin_ver bigint not null default 0;
create table if not exists kuji_cutin (
  id  int primary key default 1 check (id = 1),
  img text
);
alter table kuji_cutin enable row level security;
drop policy if exists r on kuji_cutin; create policy r on kuji_cutin for select using (true);

-- 賞（ランク）単位でカットインのオン・オフ
create or replace function kuji_set_rank_cutin(pass text, sid uuid, p_rank text, p_on boolean) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _kuji_need(pass);
  update kuji_prizes set cutin = coalesce(p_on, false) where set_id = sid and rank = p_rank;
  if not found then raise exception 'no prize'; end if;
end $$;

-- 写真の登録・差し替え（null で削除）
create or replace function kuji_set_cutin_img(pass text, p_img text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _kuji_need(pass);
  if p_img is not null and (length(p_img) > 1000000 or p_img !~ '^data:image/(png|jpeg|webp);base64,[A-Za-z0-9+/=]+$') then
    raise exception 'bad image';
  end if;
  insert into kuji_cutin(id, img) values (1, p_img) on conflict (id) do update set img = excluded.img;
  update kuji_state set cutin_ver = cutin_ver + 1 where id = 1;
end $$;
grant execute on function kuji_set_rank_cutin(text, uuid, text, boolean), kuji_set_cutin_img(text, text) to anon, authenticated;
