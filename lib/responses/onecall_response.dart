///
/// Response models for the OpenWeatherMap **One Call API 4.0**.
///
/// One Call 4.0 returns a flat `data` array for every timeline endpoint
/// (current / hourly / daily / historical). The individual record shapes are
/// unchanged from 3.0, so the [Hourly], [Daily], [Current], [Weather] and
/// [Rain] classes are reused. The top-level wrapper [OneCallResponse] detects
/// whether `data` holds hourly or daily records by inspecting the shape of
/// `temp` (a number for hourly/current, an object for daily).
///
/// See https://openweathermap.org/api/one-call-4
///
library;

import 'served_stale.dart';

/// Parse a precipitation value that may be either a bare number (3.0-style
/// daily `rain`/`snow`) or an object with a `1h` key (4.0-style).
num? _precip(dynamic value) {
  if (value is num) return value;
  if (value is Map && value['1h'] is num) return value['1h'];
  return null;
}

/// One Call 4.0 returns some historically-integer fields (e.g. `pressure`)
/// as doubles; stored 3.0-era docs hold ints. Accept either.
int? _asInt(dynamic value) => value is num ? value.round() : null;

enum TimelineKind { hourly, daily }

class OneCallResponse with ServedStale {
  num? lat;
  num? lon;
  String? timezone;
  int? timezoneOffset;
  Current? current;
  List<Minutely>? minutely;
  List<Hourly>? hourly;
  List<Daily>? daily;
  // Antecedent ("lead-up") daily records split out by WeatherFetcher from the
  // same daily-timeline response that also holds the forecast (days before
  // today). Transient - never parsed from JSON or serialized; derived in the
  // fetcher so the ML leadup collection gets the past-day slice without an
  // extra One Call API call.
  List<Daily>? leadUpDaily;

  OneCallResponse(
      {this.lat,
      this.lon,
      this.timezone,
      this.timezoneOffset,
      this.current,
      this.minutely,
      this.hourly,
      this.daily,
      this.leadUpDaily});

  OneCallResponse.fromJson(Map<String, dynamic> json) {
    lat = json['lat'];
    lon = json['lon'];
    timezone = json['timezone'];
    timezoneOffset = json['timezone_offset'];
    // One Call API 4.0 wraps every timeline in a flat `data` array. The record
    // type is detected from the shape of `temp`: daily records carry `temp` as
    // an object ({day,min,max,...}) while hourly/current records carry `temp`
    // as a number.
    final data = json['data'];
    if (data != null && data is List) {
      if (data.isNotEmpty) {
        final first = data[0] as Map<String, dynamic>;
        if (first['temp'] is Map) {
          daily = data.map((v) => Daily.fromJson(v as Map<String, dynamic>)).toList();
        } else {
          hourly = data.map((v) => Hourly.fromJson(v as Map<String, dynamic>)).toList();
        }
      }
    }
  }

  /// One Call 4.0 timeline parser where the CALLER states which timeline it
  /// requested. Empty/missing `data` binds an empty list of that kind, so
  /// downstream code can distinguish "no records" from "not this kind of
  /// response". A wrong-shape record fails here, at the parse site.
  OneCallResponse.fromTimelineJson(Map<String, dynamic> json, TimelineKind kind) {
    lat = json['lat'];
    lon = json['lon'];
    timezone = json['timezone'];
    timezoneOffset = json['timezone_offset'];
    final data = (json['data'] as List?) ?? const [];
    if (kind == TimelineKind.daily) {
      daily = data.map((v) => Daily.fromJson(v as Map<String, dynamic>)).toList();
    } else {
      hourly = data.map((v) => Hourly.fromJson(v as Map<String, dynamic>)).toList();
    }
  }

  /// One Call 3.0 (`/data/3.0/onecall`), the stand-in when a 4.0 timeline
  /// request fails. It returns the blocks it was not told to exclude:
  /// `hourly` (48 hours from the current hour) and `daily` (8 days from
  /// location-local today). The record shapes are the ones [Hourly] and
  /// [Daily] were written for, and most of the stored training history was
  /// recorded from this API.
  OneCallResponse.fromOneCall3Json(Map<String, dynamic> json) {
    lat = json['lat'];
    lon = json['lon'];
    timezone = json['timezone'];
    timezoneOffset = json['timezone_offset'];
    final h = json['hourly'];
    if (h is List) {
      hourly = h.map((v) => Hourly.fromJson(v as Map<String, dynamic>)).toList();
    }
    final d = json['daily'];
    if (d is List) {
      daily = d.map((v) => Daily.fromJson(v as Map<String, dynamic>)).toList();
    }
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['lat'] = this.lat;
    data['lon'] = this.lon;
    data['timezone'] = this.timezone;
    data['timezone_offset'] = this.timezoneOffset;
    if (this.hourly != null) {
      data['hourly'] = this.hourly!.map((v) => v.toJson()).toList();
    }
    if (this.daily != null) {
      data['daily'] = this.daily!.map((v) => v.toJson()).toList();
    }
    return data;
  }
}

class Current {
  int? dt;
  int? sunrise;
  int? sunset;
  num? temp;
  num? feelsLike;
  int? pressure;
  int? humidity;
  num? dewPoint;
  num? uvi;
  int? clouds;
  int? visibility;
  num? windSpeed;
  int? windDeg;
  num? windGust;
  List<Weather>? weather;

  Current(
      {this.dt,
      this.sunrise,
      this.sunset,
      this.temp,
      this.feelsLike,
      this.pressure,
      this.humidity,
      this.dewPoint,
      this.uvi,
      this.clouds,
      this.visibility,
      this.windSpeed,
      this.windDeg,
      this.windGust,
      this.weather});

  Current.fromJson(Map<String, dynamic> json) {
    dt = _asInt(json['dt']);
    sunrise = _asInt(json['sunrise']);
    sunset = _asInt(json['sunset']);
    temp = json['temp'];
    feelsLike = json['feels_like'];
    pressure = _asInt(json['pressure']);
    humidity = _asInt(json['humidity']);
    dewPoint = json['dew_point'];
    uvi = json['uvi'];
    clouds = _asInt(json['clouds']);
    visibility = _asInt(json['visibility']);
    windSpeed = json['wind_speed'];
    windDeg = _asInt(json['wind_deg']);
    windGust = json['wind_gust'];
    if (json['weather'] != null) {
      weather = <Weather>[];
      json['weather'].forEach((v) {
        weather!.add(new Weather.fromJson(v));
      });
    }
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['dt'] = this.dt;
    data['sunrise'] = this.sunrise;
    data['sunset'] = this.sunset;
    data['temp'] = this.temp;
    data['feels_like'] = this.feelsLike;
    data['pressure'] = this.pressure;
    data['humidity'] = this.humidity;
    data['dew_point'] = this.dewPoint;
    data['uvi'] = this.uvi;
    data['clouds'] = this.clouds;
    data['visibility'] = this.visibility;
    data['wind_speed'] = this.windSpeed;
    data['wind_deg'] = this.windDeg;
    data['wind_gust'] = this.windGust;
    if (this.weather != null) {
      data['weather'] = this.weather!.map((v) => v.toJson()).toList();
    }
    return data;
  }
}

class Weather {
  int? id;
  String? main;
  String? description;
  String? icon;

  Weather({this.id, this.main, this.description, this.icon});

  Weather.fromJson(Map<String, dynamic> json) {
    id = json['id'];
    main = json['main'];
    description = json['description'];
    icon = json['icon'];
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['id'] = this.id;
    data['main'] = this.main;
    data['description'] = this.description;
    data['icon'] = this.icon;
    return data;
  }
}

class Minutely {
  int? dt;
  int? precipitation;

  Minutely({this.dt, this.precipitation});

  Minutely.fromJson(Map<String, dynamic> json) {
    dt = _asInt(json['dt']);
    precipitation = _asInt(json['precipitation']);
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['dt'] = this.dt;
    data['precipitation'] = this.precipitation;
    return data;
  }
}

class Hourly {
  int? dt;
  num? temp;
  num? feelsLike;
  int? pressure;
  int? humidity;
  num? dewPoint;
  num? uvi;
  int? clouds;
  int? visibility;
  num? windSpeed;
  int? windDeg;
  num? windGust;
  List<Weather>? weather;
  num? pop;
  Rain? rain;

  Hourly(
      {this.dt,
      this.temp,
      this.feelsLike,
      this.pressure,
      this.humidity,
      this.dewPoint,
      this.uvi,
      this.clouds,
      this.visibility,
      this.windSpeed,
      this.windDeg,
      this.windGust,
      this.weather,
      this.pop,
      this.rain});

  Hourly.fromJson(Map<String, dynamic> json) {
    dt = _asInt(json['dt']);
    temp = json['temp'];
    feelsLike = json['feels_like'];
    pressure = _asInt(json['pressure']);
    humidity = _asInt(json['humidity']);
    dewPoint = json['dew_point'];
    uvi = json['uvi'];
    clouds = _asInt(json['clouds']);
    visibility = _asInt(json['visibility']);
    windSpeed = json['wind_speed'];
    windDeg = _asInt(json['wind_deg']);
    windGust = json['wind_gust'];
    if (json['weather'] != null) {
      weather = <Weather>[];
      json['weather'].forEach((v) {
        weather!.add(new Weather.fromJson(v));
      });
    }
    pop = json['pop'];
    // Rain may be {'1h': n} (4.0-style) or a bare number (3.0-style) - accept
    // both, mirroring Daily's _precip handling.
    final rainNum = _precip(json['rain']);
    rain = rainNum != null ? Rain(d1h: rainNum) : null;
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['dt'] = this.dt;
    data['temp'] = this.temp;
    data['feels_like'] = this.feelsLike;
    data['pressure'] = this.pressure;
    data['humidity'] = this.humidity;
    data['dew_point'] = this.dewPoint;
    data['uvi'] = this.uvi;
    data['clouds'] = this.clouds;
    data['visibility'] = this.visibility;
    data['wind_speed'] = this.windSpeed;
    data['wind_deg'] = this.windDeg;
    data['wind_gust'] = this.windGust;
    if (this.weather != null) {
      data['weather'] = this.weather!.map((v) => v.toJson()).toList();
    }
    data['pop'] = this.pop;
    if (this.rain != null) {
      data['rain'] = this.rain!.toJson();
    }
    return data;
  }
}

class Rain {
  num? d1h;

  Rain({this.d1h});

  Rain.fromJson(Map<String, dynamic> json) {
    d1h = json['1h'];
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['1h'] = this.d1h;
    return data;
  }
}

class Daily {
  int? dt;
  int? sunrise;
  int? sunset;
  int? moonrise;
  int? moonset;
  num? moonPhase;
  String? summary;
  Temp? temp;
  FeelsLike? feelsLike;
  int? pressure;
  int? humidity;
  num? dewPoint;
  num? windSpeed;
  int? windDeg;
  num? windGust;
  List<Weather>? weather;
  int? clouds;
  num? pop;
  num? uvi;
  num? rain;

  Daily(
      {this.dt,
      this.sunrise,
      this.sunset,
      this.moonrise,
      this.moonset,
      this.moonPhase,
      this.summary,
      this.temp,
      this.feelsLike,
      this.pressure,
      this.humidity,
      this.dewPoint,
      this.windSpeed,
      this.windDeg,
      this.windGust,
      this.weather,
      this.clouds,
      this.pop,
      this.uvi,
      this.rain});

  Daily.fromJson(Map<String, dynamic> json) {
    dt = _asInt(json['dt']);
    sunrise = _asInt(json['sunrise']);
    sunset = _asInt(json['sunset']);
    moonrise = _asInt(json['moonrise']);
    moonset = _asInt(json['moonset']);
    moonPhase = json['moon_phase'];
    summary = json['summary'];
    temp = json['temp'] != null ? new Temp.fromJson(json['temp']) : null;
    feelsLike = json['feels_like'] != null ? new FeelsLike.fromJson(json['feels_like']) : null;
    pressure = _asInt(json['pressure']);
    humidity = _asInt(json['humidity']);
    dewPoint = json['dew_point'];
    windSpeed = json['wind_speed'];
    windDeg = _asInt(json['wind_deg']);
    windGust = json['wind_gust'];
    if (json['weather'] != null) {
      weather = <Weather>[];
      json['weather'].forEach((v) {
        weather!.add(new Weather.fromJson(v));
      });
    }
    clouds = _asInt(json['clouds']);
    pop = json['pop'];
    uvi = json['uvi'];
    // One Call 4.0 may return daily precipitation as an object with a `1h`
    // key; 3.0 returned a bare number. Accept either.
    rain = _precip(json['rain']);
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['dt'] = this.dt;
    data['sunrise'] = this.sunrise;
    data['sunset'] = this.sunset;
    data['moonrise'] = this.moonrise;
    data['moonset'] = this.moonset;
    data['moon_phase'] = this.moonPhase;
    data['summary'] = this.summary;
    if (this.temp != null) {
      data['temp'] = this.temp!.toJson();
    }
    if (this.feelsLike != null) {
      data['feels_like'] = this.feelsLike!.toJson();
    }
    data['pressure'] = this.pressure;
    data['humidity'] = this.humidity;
    data['dew_point'] = this.dewPoint;
    data['wind_speed'] = this.windSpeed;
    data['wind_deg'] = this.windDeg;
    data['wind_gust'] = this.windGust;
    if (this.weather != null) {
      data['weather'] = this.weather!.map((v) => v.toJson()).toList();
    }
    data['clouds'] = this.clouds;
    data['pop'] = this.pop;
    data['uvi'] = this.uvi;
    data['rain'] = this.rain;
    return data;
  }
}

class Temp {
  num? day;
  num? min;
  num? max;
  num? night;
  num? eve;
  num? morn;

  Temp({this.day, this.min, this.max, this.night, this.eve, this.morn});

  Temp.fromJson(Map<String, dynamic> json) {
    day = json['day'];
    min = json['min'];
    max = json['max'];
    night = json['night'];
    eve = json['eve'];
    morn = json['morn'];
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['day'] = this.day;
    data['min'] = this.min;
    data['max'] = this.max;
    data['night'] = this.night;
    data['eve'] = this.eve;
    data['morn'] = this.morn;
    return data;
  }
}

class FeelsLike {
  num? day;
  num? night;
  num? eve;
  num? morn;

  FeelsLike({this.day, this.night, this.eve, this.morn});

  FeelsLike.fromJson(Map<String, dynamic> json) {
    day = json['day'];
    night = json['night'];
    eve = json['eve'];
    morn = json['morn'];
  }

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = new Map<String, dynamic>();
    data['day'] = this.day;
    data['night'] = this.night;
    data['eve'] = this.eve;
    data['morn'] = this.morn;
    return data;
  }
}
