-- 班级管理系统 · Supabase 云端同步初始化脚本
-- 在 Supabase Dashboard -> SQL Editor 中整段粘贴并 Run 一次即可。
-- 也可以在本机双击 D:\client-build\tools\apply-schema.bat 自动部署（不用打开网页）。
-- 默认管理员密码仍是 123；登录后在「设置」里修改。
-- v1.21：网页端已移除内置的学生名单与教师名单，成员信息只存在于云端数据里；
--        同时客户端增加了请求节流与失败退避，降低被反复刷新耗尽免费额度的风险。
-- v1.22：云同步改为「服务端按 id 合并」（merge_records_jsonb），save_state 不再整份覆盖；
--        客户端也做了同样的合并，并在应用云端数据前校验结构与记录数、保留本机回滚快照；
--        新增「自动云同步」总开关，关闭后纯本地运行、不产生任何云端请求。
--        新增 schema_version() 结构版本标记：网页端会比对它，发现服务端落后就在
--        同步设置里提示「服务端需要重新部署」，避免改完却以为没生效。
--        !! 以后每次改动本文件的结构，都要同步修改 schema_version() 的返回值和
--        index.html 里的 SCHEMA_WANT，两边必须一致。
--        注意（已知风险，按需求暂不处理）：publishable key 必须写在静态网页里，
--        因此任何拿到网页源码的人都可能以 anon 身份读取 class_state.payload。
--        这里保留只读 RLS 是为了不加访问码也能正常拉取数据；如需更严格的隔离，
--        可再改为 security definer 的 get_state() 函数并收紧 class_state 的 select 策略。

create extension if not exists pgcrypto with schema extensions;

-- 1) 全班数据（一个固定行，payload 就是页面导出的那份 JSON）
create table if not exists public.class_state (
  id text primary key,
  payload jsonb not null default '{}'::jsonb,
  rev bigint not null default 1,
  updated_at timestamptz not null default now()
);

insert into public.class_state (id, payload)
values ('main', '{}'::jsonb)
on conflict (id) do nothing;

-- 2) 管理员密码哈希（不对外暴露）
create table if not exists public.class_secret (
  id text primary key,
  pwd_hash text not null
);

insert into public.class_secret (id, pwd_hash)
values ('admin', crypt('123', gen_salt('bf')))
on conflict (id) do nothing;

-- 3) RLS：全班数据只读公开；写入只能走下面的函数
alter table public.class_state enable row level security;
alter table public.class_secret enable row level security;

drop policy if exists "class_state_read" on public.class_state;
create policy "class_state_read"
  on public.class_state
  for select
  to anon, authenticated
  using (true);

-- class_secret 不建任何 policy，匿名/登录用户都不能直接读写

revoke all on table public.class_secret from anon, authenticated;
grant select on table public.class_state to anon, authenticated;
revoke insert, update, delete on table public.class_state from anon, authenticated;

-- 4) 校验管理员密码
create or replace function public.check_admin(pwd text)
returns boolean
language sql
security definer
set search_path = public, extensions, pg_temp
as $$
  select exists (
    select 1
    from public.class_secret
    where id = 'admin'
      and pwd_hash = crypt(pwd, pwd_hash)
  );
$$;

-- 5) 通用按 id 合并助手
--    用于所有记录型集合（作业/提醒/调课/链接/留言/请假/学生/老师/快捷组/反馈…）。
--    规则与客户端 mergeRecordList() 一致：
--      · 按 id 取并集（任一端独有的记录都保留）；
--      · 同一 id 冲突取 updatedAt（其次 createdAt/created）较新的一条；
--      · 含 replies 的记录（反馈）按回复 id 取并集；
--      · deletedAt 取最大值（软删除墓碑优先，删除可跨设备传播且不会复活）。
--    参数 p_sort 为排序依据字段（默认 createdAt），p_desc 是否倒序。
create or replace function public.merge_records_jsonb(
  p_cur jsonb,
  p_incoming jsonb,
  p_sort text default 'createdAt',
  p_desc boolean default true
)
returns jsonb
language sql
immutable
set search_path = public, extensions, pg_temp
as $$
  with all_items as (
    select value as it from jsonb_array_elements(
      case when jsonb_typeof(p_cur) = 'array' then p_cur else '[]'::jsonb end
    )
    union all
    select value as it from jsonb_array_elements(
      case when jsonb_typeof(p_incoming) = 'array' then p_incoming else '[]'::jsonb end
    )
  ),
  valid as (
    select it from all_items
    where jsonb_typeof(it) = 'object'
      and it ->> 'id' is not null and it ->> 'id' <> ''
  ),
  keyed as (
    select it ->> 'id' as id, it from valid
  ),
  replies_union as (
    select r.id, jsonb_agg(r.it order by coalesce((r.it ->> 'at')::bigint, 0)) as replies
    from (
      select distinct on (k.id, rr.it ->> 'id') k.id as id, rr.it as it
      from keyed k
      cross join lateral jsonb_array_elements(
        case when jsonb_typeof(k.it -> 'replies') = 'array' then k.it -> 'replies' else '[]'::jsonb end
      ) rr(it)
      where jsonb_typeof(rr.it) = 'object' and rr.it ->> 'id' is not null
      order by k.id, rr.it ->> 'id', coalesce((rr.it ->> 'at')::bigint, 0) desc
    ) r
    group by r.id
  ),
  grouped as (
    select
      k.id,
      (select k2.it from keyed k2 where k2.id = k.id
        order by coalesce((k2.it ->> 'updatedAt')::bigint,
                          coalesce((k2.it ->> 'createdAt')::bigint,
                                   coalesce((k2.it ->> 'created')::bigint, 0))) desc
        limit 1) as winner,
      coalesce(max(coalesce((k.it ->> 'deletedAt')::bigint, 0)), 0) as del_at,
      bool_or(jsonb_typeof(k.it -> 'replies') = 'array') as has_replies
    from keyed k
    group by k.id
  ),
  prepared as (
    select
      g.id,
      case when g.has_replies
        then jsonb_set(
               jsonb_set(g.winner, '{deletedAt}', to_jsonb(g.del_at), true),
               '{replies}', coalesce(ru.replies, jsonb_build_array()), true)
        else jsonb_set(g.winner, '{deletedAt}', to_jsonb(g.del_at), true)
      end as it
    from grouped g
    left join replies_union ru on ru.id = g.id
  )
  select coalesce(
    jsonb_agg(
      p.it
      order by
        case when p_desc then -coalesce((p.it ->> p_sort)::bigint, 0)
             else coalesce((p.it ->> p_sort)::bigint, 0) end asc
    ),
    '[]'::jsonb
  )
  from prepared p;
$$;

-- 5b) 反馈专用合并（保留旧函数名，内部转调通用实现，兼容已部署的环境）
create or replace function public.merge_issues_jsonb(p_cur jsonb, p_incoming jsonb)
returns jsonb
language sql
immutable
set search_path = public, extensions, pg_temp
as $$
  select public.merge_records_jsonb(p_cur, p_incoming, 'createdAt', true);
$$;

-- 5c) 删除墓碑合并：{集合名:{记录id:时间戳}}，同 id 取较晚的删除时间
create or replace function public.merge_tombstones_jsonb(p_cur jsonb, p_incoming jsonb)
returns jsonb
language sql
immutable
set search_path = public, extensions, pg_temp
as $$
  with kinds as (
    select jsonb_object_keys(case when jsonb_typeof(p_cur) = 'object' then p_cur else '{}'::jsonb end) as k
    union
    select jsonb_object_keys(case when jsonb_typeof(p_incoming) = 'object' then p_incoming else '{}'::jsonb end) as k
  ),
  per_kind as (
    select kinds.k as k,
           coalesce((
             select jsonb_object_agg(ids.id, ids.ts)
             from (
               select key as id, max(value::text::bigint) as ts
               from (
                 select key, value from jsonb_each(case when jsonb_typeof(p_cur -> kinds.k) = 'object' then p_cur -> kinds.k else '{}'::jsonb end)
                 union all
                 select key, value from jsonb_each(case when jsonb_typeof(p_incoming -> kinds.k) = 'object' then p_incoming -> kinds.k else '{}'::jsonb end)
               ) allv
               where value::text ~ '^[0-9]+$'
               group by key
             ) ids
           ), '{}'::jsonb) as v
    from kinds
  )
  select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from per_kind;
$$;

-- 5d) 应用墓碑：从 payload 的各集合里剔除已删除的记录
--     若记录自身的 updatedAt 晚于删除时间戳，说明删除后又被编辑过，保留该记录。
create or replace function public.apply_tombstones_jsonb(p_payload jsonb)
returns jsonb
language plpgsql
immutable
set search_path = public, extensions, pg_temp
as $$
declare
  res jsonb := p_payload;
  tombs jsonb;
  k text;
  arr jsonb;
begin
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    return p_payload;
  end if;
  tombs := p_payload -> 'deleted';
  if tombs is null or jsonb_typeof(tombs) <> 'object' then
    return res;
  end if;
  for k in select jsonb_object_keys(tombs) loop
    arr := res -> k;
    if jsonb_typeof(arr) = 'array' and jsonb_typeof(tombs -> k) = 'object' then
      res := jsonb_set(
        res,
        array[k],
        coalesce((
          select jsonb_agg(t.it order by coalesce((t.it ->> 'createdAt')::bigint, 0) desc)
          from jsonb_array_elements(arr) as t(it)
          where (tombs -> k ->> (t.it ->> 'id')) is null
             or coalesce((t.it ->> 'updatedAt')::bigint, 0) > coalesce((tombs -> k ->> (t.it ->> 'id'))::bigint, 0)
        ), '[]'::jsonb),
        true
      );
    end if;
  end loop;
  return res;
end;
$$;

-- 5.5) 增量操作日志（op-log）：客户端只上传“这次改了什么”，不再整份覆盖
--    记录型集合（homeworks/birthdays/...）的增删改走本表；settings 等非记录字段
--    仍由 save_state 整份兜底，并写一条 baseline 操作提示其他设备重新对齐。
create table if not exists public.class_ops (
  seq bigserial primary key,
  op_id text not null unique,
  device text not null default '',
  role text not null default 'guest',
  at bigint not null default 0,
  kind text not null,
  coll text not null default '',
  rec_id text not null default '',
  data jsonb,
  created_at timestamptz not null default now()
);

create index if not exists class_ops_seq_idx on public.class_ops(seq);

alter table public.class_ops enable row level security;
revoke all on table public.class_ops from anon, authenticated, public;

-- 应用一批操作：逐条按 id 合并 / 写墓碑，然后整体回写 class_state
create or replace function public.push_ops(
  pwd text,
  role text,
  ops jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  safe_role text := case when role = 'admin' then 'admin' else case when role = 'screen' then 'screen' else 'guest' end end;
  cur jsonb;
  new_rev bigint;
  op jsonb;
  n int := 0;
  coll text;
  rid text;
  stamp bigint;
  tomb jsonb;
  max_seq bigint;
  -- 班级大屏（v1.23.2）：作业与提醒集合可上传，与客户端「作业管理」权限同开同闭
  screen_colls text[] := array['homeworks','reminders','swaps'];
begin
  if ops is null or jsonb_typeof(ops) <> 'array' then
    raise exception 'ops must be a json array';
  end if;
  -- 先验身份再判空：否则空批次会绕过密码校验（v1.22.6 修）
  if safe_role = 'admin' then
    if pwd is null or not public.check_admin(pwd) then
      raise exception 'invalid admin password';
    end if;
  end if;
  if jsonb_array_length(ops) = 0 then
    return jsonb_build_object('rev', (select rev from public.class_state where id = 'main'),
                              'seq', coalesce((select max(seq) from public.class_ops), 0),
                              'applied', 0);
  end if;
  if jsonb_array_length(ops) > 300 then
    raise exception 'too many ops in one batch (max 300)';
  end if;

  select payload into cur from public.class_state where id = 'main' for update;
  if cur is null then
    cur := '{}'::jsonb;
  end if;

  for op in select * from jsonb_array_elements(ops) loop
    coll := coalesce(op ->> 'coll', '');
    rid  := coalesce(op ->> 'rec_id', '');
    stamp := coalesce((op ->> 'at')::bigint, 0);

    -- 访客身份只能改请假 / 留言 / 反馈；班级大屏额外可改作业与提醒（v1.23.2）
    -- 其余集合的操作直接丢弃
    if safe_role <> 'admin' and coll <> '' and coll not in ('leaves','messages','issues')
       and (safe_role <> 'screen' or coll <> any(screen_colls)) then
      coll := '';
    end if;

    if op ->> 'kind' = 'upsert' and coll <> '' and jsonb_typeof(op -> 'data') = 'object' then
      cur := jsonb_set(
        cur,
        array[coll],
        public.merge_records_jsonb(coalesce(cur -> coll, '[]'::jsonb), jsonb_build_array(op -> 'data')),
        true
      );
      n := n + 1;
    elsif op ->> 'kind' = 'delete' and coll <> '' and rid <> '' then
      tomb := coalesce(cur -> 'deleted', '{}'::jsonb);
      if jsonb_typeof(tomb -> coll) is distinct from 'object' then
        tomb := jsonb_set(tomb, array[coll], '{}'::jsonb, true);
      end if;
      tomb := jsonb_set(tomb, array[coll, rid], to_jsonb(stamp), true);
      cur := jsonb_set(cur, '{deleted}', tomb, true);
      n := n + 1;
    elsif op ->> 'kind' = 'set' and coll = 'settings' and jsonb_typeof(op -> 'data') = 'object' then
      cur := jsonb_set(
        cur,
        '{settings}',
        coalesce(cur -> 'settings', '{}'::jsonb) || ((op -> 'data') - 'adminPassword'),
        true
      );
      n := n + 1;
    end if;

    insert into public.class_ops(op_id, device, role, at, kind, coll, rec_id, data)
    values (
      coalesce(nullif(op ->> 'id', ''), 'op_' || gen_random_uuid()::text),
      coalesce(op ->> 'device', ''),
      safe_role,
      stamp,
      coalesce(op ->> 'kind', ''),
      coll,
      rid,
      coalesce(op -> 'data', 'null'::jsonb)
    )
    on conflict (op_id) do nothing;
  end loop;

  cur := public.apply_tombstones_jsonb(cur);

  update public.class_state
  set payload = cur,
      rev = rev + 1,
      updated_at = now()
  where id = 'main'
  returning rev into new_rev;

  select coalesce(max(seq), 0) into max_seq from public.class_ops;

  return jsonb_build_object('rev', new_rev, 'seq', max_seq, 'applied', n);
end;
$$;

revoke all on function public.push_ops(text, text, jsonb) from public;
grant execute on function public.push_ops(text, text, jsonb) to anon, authenticated;

-- 拉取增量：返回 since 之后的操作（默认最多 300 条）以及当前最大 seq
create or replace function public.pull_ops(since bigint default 0, limit_n int default 300)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  head bigint;
  lim int;
  out jsonb;
begin
  lim := greatest(1, least(coalesce(limit_n, 300), 500));
  select coalesce(max(seq), 0) into head from public.class_ops;

  select coalesce(
           jsonb_agg(
             jsonb_build_object(
               'seq', o.seq,
               'id', o.op_id,
               'kind', o.kind,
               'coll', o.coll,
               'rec_id', o.rec_id,
               'at', o.at,
               'data', o.data
             )
             order by o.seq
           ),
           '[]'::jsonb
         )
  into out
  from (
    select seq, op_id, kind, coll, rec_id, at, data
    from public.class_ops
    where seq > coalesce(since, 0)
    order by seq
    limit lim
  ) o;

  return jsonb_build_object('head', head, 'ops', out);
end;
$$;

revoke all on function public.pull_ops(bigint, int) from public;
grant execute on function public.pull_ops(bigint, int) to anon, authenticated;

-- 6) 保存数据（服务端按 id 合并，不再整份覆盖）
--    role = admin：以云端为底、叠加本次上传，再对每个集合按 id 合并（并集 + 墓碑优先）
--    role = screen：在 guest 基础上额外允许改 homeworks / reminders / swaps（与客户端
--                  「作业管理」权限同开同闭，客户端只在大屏开了作业权限时才上传）
--    role = guest：只允许改 leaves / messages / issues，其余字段原样保留
--    合并规则见 merge_records_jsonb()：任何一端独有的记录都会保留，
--    删除通过 deletedAt / deleted 墓碑传播，所以多设备同时改数据不会再互相抹掉。
create or replace function public.save_state(
  pwd text,
  role text,
  data jsonb,
  touch_guest boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  cur jsonb;
  merged jsonb;
  new_rev bigint;
  safe_role text := case when role = 'admin' then 'admin'
                    else case when role = 'screen' then 'screen' else 'guest' end end;
  leaves_val jsonb;
  messages_val jsonb;
  issues_val jsonb;
  k text;
  list_keys text[] := array['homeworks','reminders','swaps','links','quotes','birthdays','teachers','rosterGroups'];
  -- 班级大屏（v1.23.2）：作业与提醒集合可上传，与客户端「作业管理」权限同开同闭
  screen_colls text[] := array['homeworks','reminders','swaps'];
begin
  if data is null or jsonb_typeof(data) <> 'object' then
    raise exception 'data must be a json object';
  end if;

  select payload into cur
  from public.class_state
  where id = 'main'
  for update;

  if cur is null then
    cur := '{}'::jsonb;
  end if;

  if safe_role = 'admin' then
    if pwd is null or not public.check_admin(pwd) then
      raise exception 'invalid admin password';
    end if;

    -- 以云端为底再叠加本次上传：云端独有的字段（如旧墓碑、归档）不会被整份上传丢掉
    merged := coalesce(cur, '{}'::jsonb) || (data - 'adminPassword');
    if jsonb_typeof(merged -> 'settings') = 'object' then
      merged := jsonb_set(merged, '{settings}', (merged -> 'settings') - 'adminPassword', true);
    end if;

    -- 记录型集合逐个与云端按 id 合并：上传方独有的新增进来，云端独有的保留，删除用墓碑
    foreach k in array list_keys loop
      if jsonb_typeof(data -> k) = 'array' or jsonb_typeof(cur -> k) = 'array' then
        merged := jsonb_set(
          merged,
          array[k],
          public.merge_records_jsonb(coalesce(cur -> k, '[]'::jsonb), coalesce(data -> k, '[]'::jsonb)),
          true
        );
      end if;
    end loop;

    -- 谁改就并谁：请假与留言按 id 合并（touch_guest 只影响访客能否写，不再决定能否保留）
    merged := jsonb_set(
      merged,
      '{leaves}',
      public.merge_records_jsonb(coalesce(cur -> 'leaves', '[]'::jsonb),
                                 coalesce(data -> 'leaves', coalesce(cur -> 'leaves', '[]'::jsonb))),
      true
    );
    merged := jsonb_set(
      merged,
      '{messages}',
      public.merge_records_jsonb(coalesce(cur -> 'messages', '[]'::jsonb),
                                 coalesce(data -> 'messages', coalesce(cur -> 'messages', '[]'::jsonb))),
      true
    );
    -- 反馈始终按 id 合并，管理员整份上传也不会抹掉云端已有的反馈
    merged := jsonb_set(
      merged,
      '{issues}',
      public.merge_records_jsonb(coalesce(cur -> 'issues', '[]'::jsonb), coalesce(data -> 'issues', '[]'::jsonb)),
      true
    );
    -- 收藏（字符串数组）与打卡名单（{日期:[id]}）取并集
    if jsonb_typeof(data -> 'favorites') = 'array' or jsonb_typeof(cur -> 'favorites') = 'array' then
      merged := jsonb_set(
        merged,
        '{favorites}',
        coalesce((
          select jsonb_agg(distinct v)
          from (
            select jsonb_array_elements_text(case when jsonb_typeof(cur -> 'favorites') = 'array' then cur -> 'favorites' else '[]'::jsonb end) as v
            union
            select jsonb_array_elements_text(case when jsonb_typeof(data -> 'favorites') = 'array' then data -> 'favorites' else '[]'::jsonb end) as v
          ) s
        ), '[]'::jsonb),
        true
      );
    end if;
    if jsonb_typeof(data -> 'expected') = 'object' or jsonb_typeof(cur -> 'expected') = 'object' then
      merged := jsonb_set(
        merged,
        '{expected}',
        coalesce(cur -> 'expected', '{}'::jsonb) || coalesce(data -> 'expected', '{}'::jsonb),
        true
      );
    end if;
    -- 删除墓碑并集：两端记录过的删除都保留，取较晚时间戳
    merged := jsonb_set(
      merged,
      '{deleted}',
      public.merge_tombstones_jsonb(cur -> 'deleted', data -> 'deleted'),
      true
    );
    -- 应用墓碑：从各集合里剔除已删除的记录（删除能跨设备传播，不会被别的设备同步回来）
    merged := public.apply_tombstones_jsonb(merged);
  else
    if jsonb_typeof(data -> 'leaves') = 'array' then
      leaves_val := public.merge_records_jsonb(coalesce(cur -> 'leaves', '[]'::jsonb), data -> 'leaves');
    else
      leaves_val := coalesce(cur -> 'leaves', '[]'::jsonb);
    end if;

    if jsonb_typeof(data -> 'messages') = 'array' then
      messages_val := public.merge_records_jsonb(coalesce(cur -> 'messages', '[]'::jsonb), data -> 'messages');
    else
      messages_val := coalesce(cur -> 'messages', '[]'::jsonb);
    end if;

    -- Issue 看板是共享反馈：按 id 合并（新增保留、删除用墓碑），不再整数组覆盖。
    if jsonb_typeof(data -> 'issues') = 'array' then
      issues_val := public.merge_records_jsonb(coalesce(cur -> 'issues', '[]'::jsonb), data -> 'issues');
    else
      issues_val := coalesce(cur -> 'issues', '[]'::jsonb);
    end if;

    merged := cur
      || jsonb_build_object('leaves', leaves_val)
      || jsonb_build_object('messages', messages_val)
      || jsonb_build_object('issues', issues_val);
    -- 班级大屏（v1.23.2）：额外合并作业与提醒集合，与客户端「作业管理」权限同开同闭
    if safe_role = 'screen' then
      foreach k in array screen_colls loop
        if jsonb_typeof(data -> k) = 'array' then
          merged := jsonb_set(
            merged,
            array[k],
            public.merge_records_jsonb(coalesce(cur -> k, '[]'::jsonb), data -> k),
            true
          );
        end if;
      end loop;
    end if;
    -- 访客删除的请假 / 留言同样用墓碑传播
    merged := jsonb_set(
      merged,
      '{deleted}',
      public.merge_tombstones_jsonb(cur -> 'deleted', data -> 'deleted'),
      true
    );
    merged := public.apply_tombstones_jsonb(merged);
  end if;

  update public.class_state
  set payload = merged,
      rev = rev + 1,
      updated_at = now()
  where id = 'main'
  returning rev into new_rev;

  -- 整份保存后写一条基线操作：其他设备看到 baseline 就改为整份重新对齐，
  -- 而不是把这条当成普通增量去逐条应用（避免重复/错序）。
  insert into public.class_ops(op_id, device, role, at, kind, coll, rec_id, data)
  values (
    'base_' || new_rev::text,
    '',
    safe_role,
    (extract(epoch from clock_timestamp()) * 1000)::bigint,
    'baseline',
    '',
    '',
    '{}'::jsonb
  )
  on conflict (op_id) do nothing;

  return jsonb_build_object('rev', new_rev, 'payload', merged);
end;
$$;

-- 6) 修改管理员密码
create or replace function public.change_admin_pwd(old_pwd text, new_pwd text)
returns boolean
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
begin
  if old_pwd is null or not public.check_admin(old_pwd) then
    raise exception 'invalid old password';
  end if;

  if new_pwd is null or length(new_pwd) < 1 or length(new_pwd) > 64 then
    raise exception 'new password must be 1-64 characters';
  end if;

  update public.class_secret
  set pwd_hash = crypt(new_pwd, gen_salt('bf'))
  where id = 'admin';

  return true;
end;
$$;

-- 7) 只允许匿名/登录用户调用这三个函数
revoke all on function public.check_admin(text) from public;
revoke all on function public.save_state(text, text, jsonb, boolean) from public;
revoke all on function public.change_admin_pwd(text, text) from public;
-- 合并用的辅助函数只在服务端内部调用，不开放给客户端
revoke all on function public.merge_records_jsonb(jsonb, jsonb, text, boolean) from public, anon, authenticated;
revoke all on function public.merge_issues_jsonb(jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.merge_tombstones_jsonb(jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.apply_tombstones_jsonb(jsonb) from public, anon, authenticated;

grant execute on function public.check_admin(text) to anon, authenticated;
grant execute on function public.save_state(text, text, jsonb, boolean) to anon, authenticated;
grant execute on function public.change_admin_pwd(text, text) to anon, authenticated;

notify pgrst, 'reload schema';

-- 8) 云端每日备份（每天 00:00 北京时间，仅保留最近 5 天）
--    pg_cron 在 Supabase 中通常需要先在 Dashboard -> Database -> Extensions 启用。
create table if not exists public.class_state_backups (
  id bigserial primary key,
  backup_date date not null unique,
  payload jsonb not null,
  rev bigint not null default 0,
  created_at timestamptz not null default now()
);

alter table public.class_state_backups enable row level security;

drop policy if exists "class_state_backups_read" on public.class_state_backups;
create policy "class_state_backups_read"
  on public.class_state_backups
  for select
  to anon, authenticated
  using (true);

grant select on table public.class_state_backups to anon, authenticated;
revoke insert, update, delete on table public.class_state_backups from anon, authenticated;

create or replace function public.create_class_backup()
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_day date := (now() at time zone 'Asia/Shanghai')::date;
  v_payload jsonb;
  v_rev bigint;
begin
  select payload, rev into v_payload, v_rev
  from public.class_state
  where id = 'main';

  if v_payload is null then
    return jsonb_build_object('ok', false, 'reason', 'no class_state');
  end if;

  insert into public.class_state_backups (backup_date, payload, rev, created_at)
  values (v_day, v_payload, coalesce(v_rev, 0), now())
  on conflict (backup_date) do update
    set payload = excluded.payload,
        rev = excluded.rev,
        created_at = now();

  delete from public.class_state_backups
  where backup_date < v_day - 4;

  delete from public.class_manual_backups
  where expires_at <= now();

  return jsonb_build_object(
    'ok', true,
    'backup_date', v_day,
    'rev', coalesce(v_rev, 0),
    'kept_days', 5
  );
end;
$$;

revoke all on function public.create_class_backup() from public;

-- 9) 手动一次性云端备份（覆盖云端前可选创建，保留 1 天）
create table if not exists public.class_manual_backups (
  id bigserial primary key,
  payload jsonb not null,
  rev bigint not null default 0,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);

alter table public.class_manual_backups enable row level security;

drop policy if exists "class_manual_backups_read" on public.class_manual_backups;
create policy "class_manual_backups_read"
  on public.class_manual_backups
  for select
  to anon, authenticated
  using (true);

grant select on table public.class_manual_backups to anon, authenticated;
revoke insert, update, delete on table public.class_manual_backups from anon, authenticated;

create or replace function public.create_manual_backup(pwd text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_now timestamptz := now();
  v_expires timestamptz := now() + interval '1 day';
  v_payload jsonb;
  v_rev bigint;
  v_id bigint;
begin
  if not coalesce(public.check_admin(pwd), false) then
    return jsonb_build_object('ok', false, 'reason', 'bad_password');
  end if;

  select payload, rev into v_payload, v_rev
  from public.class_state
  where id = 'main';

  if v_payload is null then
    return jsonb_build_object('ok', false, 'reason', 'no class_state');
  end if;

  delete from public.class_manual_backups where expires_at <= v_now;

  insert into public.class_manual_backups (payload, rev, created_at, expires_at)
  values (v_payload, coalesce(v_rev, 0), v_now, v_expires)
  returning id into v_id;

  return jsonb_build_object(
    'ok', true,
    'id', v_id,
    'rev', coalesce(v_rev, 0),
    'created_at', v_now,
    'expires_at', v_expires
  );
end;
$$;

revoke all on function public.create_manual_backup(text) from public;
grant execute on function public.create_manual_backup(text) to anon, authenticated;

-- 结构版本标记：客户端 / 自动部署脚本用它判断「服务端是否已经更新」。
-- 每次改动本文件的结构（新表、新列、新函数、合并规则变化）都必须同步修改下面的返回值，
-- 否则 apply-schema 会认为服务端已是最新而跳过部署。
create or replace function public.schema_version()
returns text
language sql
immutable
as $$ select '1.25'::text $$;

revoke all on function public.schema_version() from public;
grant execute on function public.schema_version() to anon, authenticated;

-- 每天 UTC 16:00 = 北京时间次日 00:00；若 pg_cron 未启用会给出提示，不影响手动云同步。
do $$
begin
  create extension if not exists pg_cron;
  begin
    perform cron.unschedule('class-daily-backup');
  exception when others then null;
  end;
  perform cron.schedule(
    'class-daily-backup',
    '0 16 * * *',
    'select public.create_class_backup();'
  );
exception when others then
  raise notice 'pg_cron 未启用：请先在 Dashboard -> Database -> Extensions 打开 pg_cron，再重新执行本段。';
end $$;

notify pgrst, 'reload schema';
