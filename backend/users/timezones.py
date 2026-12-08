from zoneinfo import available_timezones

from django.conf import settings


def user_timezone_choices():
    return [(name, name) for name in sorted(available_timezones())]


def default_user_timezone():
    return settings.TIME_ZONE
