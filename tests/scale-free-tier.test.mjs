import test from 'node:test';
import assert from 'node:assert/strict';
import {createDatabase,seedDatabase} from './helpers/database.mjs';

async function setup(){const db=await createDatabase();await seedDatabase(db);return db}
const newJob=async(db,days=2)=>(await db.query(`select to_jsonb(st_create_job(1,jsonb_build_object('objectId',1,'serviceDate',(current_date+${days})::text))) as job`)).rows[0].job;
const told=async(db,type='MARKETPLACE')=>(await db.query("select user_id from st_notifications where type=$1 order by user_id",[type])).rows.map(r=>Number(r.user_id));
const cleanerUsers=async db=>(await db.query('select id,user_id from st_cleaners order by id')).rows.map(r=>({id:Number(r.id),user:Number(r.user_id)}));

test('a new cleaning is announced only to cleaners in its zone; no zone preference means every zone',async()=>{
 const db=await setup();try{
  const [a,b]=await cleanerUsers(db);
  await db.query("update st_objects set zone='Bratislava — Ružinov' where id=1");
  await db.query(`update st_cleaners set preferred_zones='["Petržalka"]'::jsonb where id=${a.id}`);
  await db.query(`update st_cleaners set preferred_zones='[]'::jsonb where id=${b.id}`);
  await newJob(db);
  assert.deepEqual(await told(db),[b.user]);
  await db.query('delete from st_notifications');
  await db.query(`update st_cleaners set preferred_zones='["Ružinov"]'::jsonb where id=${a.id}`);
  await newJob(db,3);
  assert.deepEqual(await told(db),[a.user,b.user].sort((x,y)=>x-y));
 }finally{await db.close()}
});

test('a cleaner who marked the day off or reached the daily limit is not notified',async()=>{
 const db=await setup();try{
  const [a,b]=await cleanerUsers(db);
  await db.query(`insert into st_cleaner_availability(cleaner_id,service_date,online,from_time,to_time) values(${a.id},current_date+5,false,'08:00','20:00') on conflict (cleaner_id,service_date) do update set online=false`);
  await db.query(`update st_cleaners set max_jobs_day=1 where id=${b.id}`);
  const busy=await newJob(db,5);
  await db.query("delete from st_notifications");
  await db.query(`update st_jobs set status='ACCEPTED',assigned_cleaner_id=${b.id} where id=$1`,[busy.id]);
  await db.query(`select to_jsonb(st_create_job(1,jsonb_build_object('objectId',2,'serviceDate',(current_date+5)::text))) as job`);
  assert.deepEqual(await told(db),[],'one is off, the other is full');
 }finally{await db.close()}
});

test('the recipient cap holds and cleaners who said they work that day come first',async()=>{
 const db=await setup();try{
  const [a,b]=await cleanerUsers(db);
  await db.query(`insert into st_cleaner_availability(cleaner_id,service_date,online,from_time,to_time) values(${b.id},current_date+4,true,'08:00','20:00') on conflict (cleaner_id,service_date) do update set online=true`);
  const job=await newJob(db,4);
  const first=(await db.query('select user_id from st_matching_cleaners($1,1)',[job.id])).rows.map(r=>Number(r.user_id));
  assert.deepEqual(first,[b.user]);
 }finally{await db.close()}
});

test('cleaner figures are aggregated in the database',async()=>{
 const db=await setup();try{
  const [a]=await cleanerUsers(db);
  const j1=await newJob(db,1),j2=await newJob(db,2);
  await db.query(`update st_jobs set status='COMPLETED',assigned_cleaner_id=${a.id},completed_at=now() where id in ($1,$2)`,[j1.id,j2.id]);
  const {rows:[row]}=await db.query('select * from st_cleaner_figures($1)',[a.id]);
  assert.equal(Number(row.completed),2);
  assert.equal(row.rating,null);
  assert.equal((await db.query("select has_function_privilege('authenticated','st_cleaner_figures(bigint)','execute') x")).rows[0].x,false);
  assert.equal((await db.query("select has_function_privilege('authenticated','st_matching_cleaners(bigint,integer)','execute') x")).rows[0].x,false);
 }finally{await db.close()}
});
