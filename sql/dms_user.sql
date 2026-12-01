-- DMS's login on RDS, with what full load + CDC needs. Run after sql/schema.sql; the password is the
-- one Terraform gave the DMS source endpoint, passed in so it is never pasted by hand:
--   scripts/rds-psql.sh -v pw="$(cd infra && terraform output -raw dms_password)" -f sql/dms_user.sql

\set ON_ERROR_STOP on
create user dms_user with password :'pw';
grant rds_replication to dms_user;
grant connect on database gpu_rental to dms_user;
grant usage on schema public to dms_user;   -- no create: heartbeat and DDL capture are off (infra/dms.tf)
grant select on all tables in schema public to dms_user;
alter default privileges in schema public grant select on tables to dms_user;
